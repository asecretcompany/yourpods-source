import SwiftData
import XCTest
@testable import YourPods

/// Moving a Vault library to sync: every gPodder type, YourPods, and each failure point. Nothing here syncs
/// on its own; the caller runs `refreshAndSync` (all sync goes through the factory).
@MainActor
final class VaultPromotionTests: XCTestCase {

    /// Answers the gPodder calls a promotion makes, and records every request. Internal, not private:
    /// `SyncSetupConnectorTests` uses it as `VaultPromotionTests.PromotionStubProtocol`.
    final class PromotionStubProtocol: URLProtocol {
        // Concurrency-safety: test-only; each test resets these in setUp and runs its requests serially.
        nonisolated(unsafe) static var requests: [(method: String, path: String)] = []
        nonisolated(unsafe) static var status = 200
        nonisolated(unsafe) static var uploadStatus = 200
        /// The body a `/migrate` answers with; `nil` answers with the gPodder body, which a Pro migrate can't decode.
        nonisolated(unsafe) static var migrateBody: String?
        /// Every request body, in order, with its path.
        nonisolated(unsafe) static var bodies: [(path: String, body: Data)] = []
        /// The `POST /playback/sync` requests (1-based) that answer 500.
        nonisolated(unsafe) static var failingPlaybackSyncs: Set<Int> = []
        nonisolated(unsafe) static var playbackSyncs = 0
        /// The `/playback/sync` items that landed, which `GET /playback/recent` then lists.
        nonisolated(unsafe) static var landed: [[String: Any]] = []

        private static let validationLock = NSLock()
        // Concurrency-safety: test-only; these three fields are accessed only under validationLock.
        nonisolated(unsafe) private static var shouldHoldValidation = false
        nonisolated(unsafe) private static var validationExpectation: XCTestExpectation?
        nonisolated(unsafe) private static var heldValidations: [PromotionStubProtocol] = []
        // Concurrency-safety: test-only; guarded by validationLock like the validation hold above.
        nonisolated(unsafe) private static var heldResponse: (suffix: String, method: String)?
        static func holdResponse(pathSuffix: String, method: String, entered: XCTestExpectation) {
            validationLock.withLock {
                heldResponse = (pathSuffix, method)
                validationExpectation = entered
            }
        }
        static var holdValidation: Bool {
            get { validationLock.withLock { shouldHoldValidation } }
            set { validationLock.withLock { shouldHoldValidation = newValue } }
        }
        static var validationEntered: XCTestExpectation? {
            get { validationLock.withLock { validationExpectation } }
            set { validationLock.withLock { validationExpectation = newValue } }
        }

        static func releaseValidation() {
            let held = validationLock.withLock {
                shouldHoldValidation = false
                heldResponse = nil
                let held = heldValidations
                heldValidations.removeAll()
                validationExpectation = nil
                return held
            }
            for request in held { request.finishLoading() }
        }

        static func reset() {
            validationLock.withLock {
                shouldHoldValidation = false; validationExpectation = nil; heldValidations = []; heldResponse = nil
            }
            requests = []; status = 200; uploadStatus = 200; migrateBody = nil
            bodies = []; failingPlaybackSyncs = []; playbackSyncs = 0; landed = []
        }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            let held = Self.validationLock.withLock { () -> Bool in
                let validation = Self.shouldHoldValidation && request.httpMethod == "GET"
                    && request.url?.path.contains("subscriptions") == true
                let response = Self.heldResponse.map {
                    request.httpMethod == $0.method && request.url?.path.hasSuffix($0.suffix) == true
                } ?? false
                guard validation || response else { return false }
                Self.heldValidations.append(self)
                Self.validationExpectation?.fulfill()
                return true
            }
            if !held { finishLoading() }
        }

        private func finishLoading() {
            let method = request.httpMethod ?? "GET"
            let path = request.url?.path ?? ""
            Self.requests.append((method, path))
            let sent = Self.bodyData(of: request)
            Self.bodies.append((path, sent))
            let isUpload = method == "POST" && path.contains("subscription")
            var code = isUpload ? Self.uploadStatus : Self.status
            if path.hasSuffix("/playback/sync") {
                Self.playbackSyncs += 1
                if Self.failingPlaybackSyncs.contains(Self.playbackSyncs) {
                    code = 500
                } else if code == 200 {
                    Self.landed += (try? JSONSerialization.jsonObject(with: sent)) as? [[String: Any]] ?? []
                }
            }
            let body: String = if path.contains("migrate"), let migrateBody = Self.migrateBody {
                migrateBody
            } else if path.hasSuffix("/playback/recent") {
                Self.recentBody()
            } else if method == "GET" && path.contains("subscriptions") {
                #"{"add":[],"remove":[],"timestamp":1}"#
            } else {
                #"{"timestamp":1,"update_urls":[]}"#
            }
            let response = HTTPURLResponse(url: request.url ?? URL(fileURLWithPath: "/"), statusCode: code,
                                           httpVersion: "HTTP/1.1", headerFields: nil)
            if let response { client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed) }
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}

        /// One page holding every row that landed, each at the event time its push carried.
        private static func recentBody() -> String {
            let states = landed.map { ["episodeUrl": $0["episode_url"] ?? "", "clientUpdatedAt": $0["client_updated_at"] ?? ""] }
            let page: [String: Any] = ["states": states, "hasMore": false]
            let data = (try? JSONSerialization.data(withJSONObject: page)) ?? Data()
            return String(decoding: data, as: UTF8.self)
        }

        /// `URLSession` moves `httpBody` into a stream before the protocol sees the request.
        private static func bodyData(of request: URLRequest) -> Data {
            if let body = request.httpBody { return body }
            guard let stream = request.httpBodyStream else { return Data() }
            stream.open()
            defer { stream.close() }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                data.append(buffer, count: count)
            }
            return data
        }
    }

    private final class ScriptedAdmission: SyncAdmission {
        var admit = true
        func admits(_ client: any SyncClient) -> Bool { admit }
        func serverReportedAccountLocked() {}
    }

    // Concurrency-safety: stateless; every member returns a constant.
    private final class StubAuthProvider: AuthProvider, @unchecked Sendable {
        var isAuthenticated: Bool { true }
        var currentUserEmail: String? { "me@example.com" }
        func signIn(email: String, password: String) async throws -> String { "stub-token" }
        func createUser(email: String, password: String) async throws -> String { "stub-token" }
        func getValidToken() async throws -> String { "stub-token" }
        func signOut() async {}
    }

    private var container: ModelContainer!
    private var manager: PodcastManager!
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var settings: SettingsManager!
    private let vault = ServerProfile(id: "promotion-test-vault", name: "Vault Mode")
    /// The profile `activeProfileId` points at while a test runs. It is NOT the profile being promoted, and it has a
    /// library of its own: a promotion that reads "the active profile's" subscriptions uploads this list instead.
    private let otherActiveID = "promotion-test-other-active"
    private let otherActiveLibrary = ["https://feeds.example.com/other-1.xml", "https://feeds.example.com/other-2.xml"]
    private var previousActiveProfileID: String?

    override func setUp() async throws {
        try await super.setUp()
        // Production reads `activeProfileId` from `UserDefaults.standard`. Set it before the manager exists.
        previousActiveProfileID = UserDefaults.standard.string(forKey: "activeProfileId")
        UserDefaults.standard.set(otherActiveID, forKey: "activeProfileId")
        UserDefaults.standard.set(try JSONEncoder().encode(Set(otherActiveLibrary)),
                                  forKey: "subscriptionUrls_\(otherActiveID)")
        container = try ModelContainer(for: Podcast.self, Episode.self,
                                       configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        manager = PodcastManager(modelContext: container.mainContext)
        suiteName = "VaultPromotionTests.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.set(try JSONEncoder().encode([vault]), forKey: "serverProfiles")
        settings = SettingsManager.withTestAccounts(defaults: defaults)
        settings.activeProfileId = vault.id
        manager.settingsManager = settings
        manager.switchActiveProfile(to: vault.id)
        PromotionStubProtocol.reset()
    }

    override func tearDown() async throws {
        KeychainHelper.shared.deletePassword(forProfileId: vault.id)
        UserDefaults.standard.removeObject(forKey: "subscriptionUrls_\(vault.id)")
        UserDefaults.standard.removeObject(forKey: "pendingSubscriptionAdds_\(vault.id)")
        UserDefaults.standard.removeObject(forKey: "pendingSubscriptionFetches_\(vault.id)")
        UserDefaults.standard.removeObject(forKey: "subscriptionUrls_\(otherActiveID)")
        if let previousActiveProfileID {
            UserDefaults.standard.set(previousActiveProfileID, forKey: "activeProfileId")
        } else {
            UserDefaults.standard.removeObject(forKey: "activeProfileId")
        }
        defaults.removePersistentDomain(forName: suiteName)
        manager = nil
        container = nil
        try await super.tearDown()
    }

    private func client(for form: ServerForm) -> GPodderClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PromotionStubProtocol.self]
        return form.makeClient(session: URLSession(configuration: config))
    }

    private func proClient() -> YourPodsProClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PromotionStubProtocol.self]
        return YourPodsProClient(baseUrl: "https://promotion-test.invalid", authProvider: StubAuthProvider(),
                                 session: URLSession(configuration: config))
    }

    private func form(_ kind: OwnServerKind, auth: AuthMethod = .manual) -> ServerForm {
        ServerForm(kind: kind, profileName: "", serverURL: "https://sync.example.com", username: "me",
                   password: "pw", deviceID: "phone", authMethod: auth)
    }

    private func saved() -> [ServerProfile] { ServerProfile.loadSaved(from: defaults) }

    private func seedLibrary(_ urls: [String]) throws {
        UserDefaults.standard.set(try JSONEncoder().encode(Set(urls)), forKey: "subscriptionUrls_\(vault.id)")
    }

    /// Calls the actual promotions: a wrapper-only test cannot catch their saved-profile writes bypassing it.
    func test_postPublicationUploadCannotContinueThroughANewerProfile_table() async throws {
        for boundary in ["gpodder-upload", "pro-migrate", "pro-history-list"] {
            for switches in [false, true] {
                PromotionStubProtocol.reset()
                let fixture = try DiscoveryProfileFixture()
                defer { fixture.remove() }
                try await fixture.seed()
                let feed = "https://feeds.example.test/\(fixture.a.id)"
                UserDefaults.standard.set(try JSONEncoder().encode(Set([feed])),
                    forKey: "subscriptionUrls_\(fixture.a.id)")
                let aAction = EpisodeAction(podcast: feed, episode: "https://audio.example.test/a.mp3", guid: "a",
                    action: "play", timestamp: 1_700_000_000, position: 600, started: 0, total: 600, device: "phone")
                let sync = try XCTUnwrap(fixture.manager.episodeActionSync)
                sync.replaceActionMap(["a": aAction])
                PromotionStubProtocol.migrateBody = #"{"subscriptionsCount":1,"episodeActionsCount":0}"#
                let entered = expectation(description: "\(boundary) request entered")
                let suffix = boundary == "gpodder-upload" ? "/subscription_change/create"
                    : (boundary == "pro-migrate" ? "/migrate" : "/playback/recent")
                PromotionStubProtocol.holdResponse(pathSuffix: suffix,
                    method: boundary == "pro-history-list" ? "GET" : "POST", entered: entered)
                let operation = Task {
                    if boundary == "gpodder-upload" {
                        let form = self.form(.nextcloud)
                        return try await fixture.manager.promoteVaultToSync(profile: fixture.a,
                            client: self.client(for: form), server: form, defaults: fixture.defaults)
                    }
                    return try await fixture.manager.promoteVaultToPro(profile: fixture.a, client: self.proClient(),
                        email: "me@example.com", baseUrl: "https://promotion-test.invalid", defaults: fixture.defaults)
                }
                let reached = await XCTWaiter.fulfillment(of: [entered], timeout: 2)
                XCTAssertEqual(reached, .completed)
                let bAction = EpisodeAction(podcast: "https://feeds.example.test/b", episode: "https://audio.example.test/b.mp3",
                    guid: "b", action: "play", timestamp: 1_700_000_100, position: 600, started: 0, total: 600, device: "phone")
                if switches {
                    do {
                        try await fixture.manager.withDiscoveryBindingPublication(profile: fixture.b,
                            activeProfileID: fixture.b.id, client: nil) {
                            fixture.settings.activeProfileId = fixture.b.id
                            fixture.manager.switchActiveProfile(to: fixture.b.id)
                            fixture.manager.setSyncClient(nil, deviceId: fixture.b.deviceId)
                        }
                    } catch {
                        PromotionStubProtocol.releaseValidation()
                        _ = await operation.result
                        throw error
                    }
                    sync.replaceActionMap(["b": bAction])
                    XCTAssertTrue(sync.completionOutbox.isEmpty, "B begins without A's completion handover")
                }
                PromotionStubProtocol.releaseValidation()
                let result = await operation.result
                let sent = try PromotionStubProtocol.bodies.filter { $0.path.hasSuffix("/playback/sync") }
                    .flatMap { try playbackItems(in: $0.body) }.map(\.episodeUrl)
                if switches {
                    if case .success = result { XCTFail("\(boundary): an old promotion must stop after its binding retires") }
                    XCTAssertEqual(fixture.settings.activeProfileId, fixture.b.id)
                    XCTAssertEqual(sync.effectiveProfileId, fixture.b.id)
                    XCTAssertEqual(sync.actionMap["b"]?.episode, bAction.episode)
                    XCTAssertTrue(sync.completionOutbox.isEmpty, "old beforeSending must not enqueue A's completion into B")
                    XCTAssertFalse(sent.contains(bAction.episode), "B history must never be uploaded through A's client")
                    if boundary == "pro-migrate" {
                        XCTAssertFalse(PromotionStubProtocol.requests.contains { $0.path.hasSuffix("/playback/recent") },
                                       "do not begin reading the live history after A lost ownership")
                    }
                } else {
                    if case .failure(let error) = result { XCTFail("unchanged \(boundary): \(error)") }
                    XCTAssertEqual(fixture.settings.activeProfileId, fixture.a.id)
                    if boundary != "gpodder-upload" { XCTAssertEqual(sent, [aAction.episode]) }
                }
            }
        }
    }

    func test_promotionsRetireVaultWorkBeforePublishingConvertedBinding() async throws {
        for backend in ["gpodder", "pro"] {
            let gate = DownloadTestGate()
            let entered = expectation(description: "promotion retirement entered \(backend)")
            let fixture = try DiscoveryProfileFixture(willCommit: {
                entered.fulfill()
                await gate.wait()
            })
            defer { fixture.remove() }
            try await fixture.seed()
            let old = try XCTUnwrap(fixture.manager.captureDiscoveryLease())
            let saved = fixture.defaults.data(forKey: "serverProfiles")
            let other = try fixture.pendingData(profile: fixture.b)
            let operation = Task {
                if backend == "gpodder" {
                    let server = self.form(.nextcloud)
                    return try await fixture.manager.promoteVaultToSync(profile: fixture.a,
                        client: self.client(for: server), server: server, defaults: fixture.defaults)
                }
                return try await fixture.manager.promoteVaultToPro(profile: fixture.a,
                    client: self.proClient(), email: "me@example.com",
                    baseUrl: "https://promotion-test.invalid", defaults: fixture.defaults)
            }
            let reached = await XCTWaiter.fulfillment(of: [entered], timeout: 2)
            XCTAssertEqual(reached, .completed, backend)
            XCTAssertEqual(fixture.defaults.data(forKey: "serverProfiles"), saved,
                "same-ID converted binding cannot publish while retirement is parked")
            XCTAssertNil(fixture.manager.currentSyncClient, "old Vault stays wired until retirement finishes")
            XCTAssertNil(fixture.manager.captureDiscoveryLease(), "old discovery lifetime must be closed")
            await gate.open()
            _ = try await operation.value
            let promoted = try XCTUnwrap(ServerProfile.loadSaved(from: fixture.defaults).first { $0.id == fixture.a.id })
            XCTAssertFalse(promoted.isLocal, backend)
            XCTAssertEqual(promoted.profileType, backend == "pro" ? .yourpodsPro : .gpodder)
            XCTAssertNotNil(fixture.manager.currentSyncClient, backend)
            XCTAssertNil(try fixture.pendingData(profile: fixture.a), "old binding metadata is retired: \(backend)")
            XCTAssertEqual(try fixture.pendingData(profile: fixture.b), other)
            XCTAssertFalse(fixture.manager.discoveryCoordinator.isCurrent(old))
            XCTAssertEqual(fixture.manager.captureDiscoveryLease()?.ownerKey,
                EpisodeDiscoveryOwner.key(profile: promoted, activeProfileID: promoted.id))
            try fixture.assertLocalDataPreserved()
        }
    }

    // MARK: - gPodder, Nextcloud, gpodder.net

    func test_promoteVaultToSync_convertsToTheChosenType_andWiresTheClient() async throws {
        let cases: [(form: ServerForm, type: ProfileType, auth: AuthMethod, name: String)] = [
            (form(.nextcloud), .gpodder, .manual, "me"),
            (form(.nextcloud, auth: .loginFlow), .gpodder, .loginFlow, "me"),
            (form(.gpodder), .gpodder, .manual, "me"),
            (form(.gpodderNet), .gpodderNet, .manual, "gpodder.net"),
        ]
        for c in cases {
            defaults.set(try JSONEncoder().encode([vault]), forKey: "serverProfiles")
            manager.setSyncClient(nil, deviceId: "local")
            _ = try await manager.promoteVaultToSync(profile: vault, client: client(for: c.form), server: c.form,
                                                     defaults: defaults)
            let profile = try XCTUnwrap(saved().first)
            XCTAssertEqual(saved().count, 1, "converted in place, not added")
            XCTAssertEqual(profile.id, vault.id)
            XCTAssertEqual(profile.profileType, c.type, "\(c.form.kind)")
            XCTAssertEqual(profile.resolvedAuthMethod, c.auth, "\(c.form.kind)")
            XCTAssertEqual(profile.baseUrl, "https://sync.example.com")
            XCTAssertEqual(profile.username, "me")
            XCTAssertEqual(profile.deviceId, "phone")
            XCTAssertEqual(profile.name, c.name)
            XCTAssertEqual(KeychainHelper.shared.password(forProfileId: vault.id), "pw")
            XCTAssertTrue(manager.currentSyncClient is GPodderClient)
        }
    }

    func test_promote_uploadsThisProfilesLibrary_andRunsNoSyncOfItsOwn() async throws {
        try seedLibrary(["https://feeds.example.com/a.xml"])
        let other = ServerProfile(id: otherActiveID, name: "Other Vault")
        defaults.set(try JSONEncoder().encode([vault, other]), forKey: "serverProfiles")
        settings.activeProfileId = otherActiveID
        manager.switchActiveProfile(to: otherActiveID)
        XCTAssertEqual(settings.activeProfileId, otherActiveID,
                       "precondition: a different profile is active, with a library of its own")
        let f = form(.nextcloud)
        let uploaded = try await manager.promoteVaultToSync(profile: vault, client: client(for: f), server: f,
                                                            defaults: defaults)
        XCTAssertEqual(uploaded, 1, "the promoted profile's one feed, not the active profile's \(otherActiveLibrary.count)")
        let calls = PromotionStubProtocol.requests.map { "\($0.method) \($0.path)" }
        XCTAssertEqual(calls, [
            "GET /index.php/apps/gpoddersync/subscriptions",
            "POST /index.php/apps/gpoddersync/subscription_change/create",
        ], "the connection check and the upload, and nothing else: the first sync is refreshAndSync's")
    }

    func test_EDGE_aFailedConnectionCheck_leavesTheVaultProfileByteIdentical() async throws {
        let before = try XCTUnwrap(defaults.data(forKey: "serverProfiles"))
        PromotionStubProtocol.status = 401
        let f = form(.gpodder)
        do {
            _ = try await manager.promoteVaultToSync(profile: vault, client: client(for: f), server: f, defaults: defaults)
            XCTFail("a refused connection check must throw")
        } catch {}
        XCTAssertEqual(defaults.data(forKey: "serverProfiles"), before)
        XCTAssertNil(KeychainHelper.shared.password(forProfileId: vault.id))
        XCTAssertNil(manager.currentSyncClient)
    }

    func test_EDGE_aLockedDevice_contactsNoServer() async throws {
        let admission = ScriptedAdmission()
        admission.admit = false
        manager.syncAdmission = admission
        let f = form(.gpodder)
        do {
            _ = try await manager.promoteVaultToSync(profile: vault, client: client(for: f), server: f, defaults: defaults)
            XCTFail("locked")
        } catch {
            XCTAssertEqual(error as? SyncUnlockError, .locked)
        }
        XCTAssertTrue(PromotionStubProtocol.requests.isEmpty, "a locked device does not contact the user's server")
    }

    func test_EDGE_anUploadFailure_saysMigrationFailed_andARetryConvertsOnce() async throws {
        try seedLibrary(["https://feeds.example.com/a.xml"])
        PromotionStubProtocol.uploadStatus = 500
        let f = form(.gpodder)
        do {
            _ = try await manager.promoteVaultToSync(profile: vault, client: client(for: f), server: f, defaults: defaults)
            XCTFail("the upload failed")
        } catch let error as PodcastManager.PromotionError {
            guard case .uploadFailed = error else { return XCTFail("expected uploadFailed, got \(error)") }
            XCTAssertTrue(error.localizedDescription.hasPrefix(AccountErrorCopy.migrationFailed("").trimmingCharacters(in: .whitespaces)))
        }
        // Between the failed upload and the retry: converted and wired, and nothing local removed.
        // `.gpodder` is the Vault profile's default type, so "converted" is the server address and account.
        let converted = try XCTUnwrap(saved().first)
        XCTAssertEqual(converted.profileType, .gpodder)
        XCTAssertFalse(converted.isLocal, "already converted: the Vault profile has no server address")
        XCTAssertEqual(converted.baseUrl, "https://sync.example.com")
        XCTAssertEqual(converted.username, "me")
        XCTAssertTrue(manager.currentSyncClient is GPodderClient, "already wired")
        XCTAssertNotNil(UserDefaults.standard.data(forKey: "subscriptionUrls_\(vault.id)"),
                        "the library list is still there")
        XCTAssertEqual(KeychainHelper.shared.password(forProfileId: vault.id), "pw", "the password is still stored")
        PromotionStubProtocol.uploadStatus = 200
        let uploaded = try await manager.promoteVaultToSync(profile: vault, client: client(for: f), server: f, defaults: defaults)
        XCTAssertEqual(uploaded, 1)
        XCTAssertEqual(saved().count, 1, "the retry found the converted profile by id")
    }

    // MARK: - YourPods

    func test_promoteVaultToPro_convertsWithTheCheckedAccount_andUploadsNothingForAnEmptyLibrary() async throws {
        // Scope the episode-action state to this fresh profile, so no history left on the simulator is uploaded.
        manager.switchActiveProfile(to: vault.id)
        let pro = YourPodsProClient(baseUrl: "https://promotion-test.invalid", authProvider: StubAuthProvider())
        let uploaded = try await manager.promoteVaultToPro(profile: vault, client: pro, email: "me@example.com",
                                                           baseUrl: "https://promotion-test.invalid", defaults: defaults)
        XCTAssertEqual(uploaded, 0)
        let profile = try XCTUnwrap(saved().first)
        XCTAssertEqual(profile.profileType, .yourpodsPro)
        XCTAssertEqual(profile.username, "me@example.com")
        XCTAssertEqual(profile.name, "me@example.com")
        XCTAssertEqual(profile.deviceId, "yourpodssync")
        XCTAssertEqual(profile.proProfileName, "yourpodssync")
        XCTAssertTrue(manager.currentSyncClient is YourPodsProClient)
    }

    func test_EDGE_aProUploadFailure_saysMigrationFailed_afterConvertingAndWiring() async throws {
        try seedLibrary(["https://feeds.example.com/a.xml"])
        PromotionStubProtocol.status = 500
        // Scope the episode-action state to this fresh profile, so no history left on the simulator is uploaded.
        manager.switchActiveProfile(to: vault.id)
        do {
            _ = try await manager.promoteVaultToPro(profile: vault, client: proClient(), email: "me@example.com",
                                                    baseUrl: "https://promotion-test.invalid", defaults: defaults)
            XCTFail("the migrate call failed")
        } catch let error as PodcastManager.PromotionError {
            guard case .uploadFailed(let detail) = error else { return XCTFail("expected uploadFailed, got \(error)") }
            XCTAssertEqual(error.localizedDescription, AccountErrorCopy.migrationFailed(detail))
        }
        XCTAssertEqual(PromotionStubProtocol.requests.map { "\($0.method) \($0.path)" }, ["POST /api/yourpods/migrate"],
                       "one upload, and no sync of its own")
        // Converted and wired, nothing local removed: running the promotion again retries the upload.
        XCTAssertEqual(saved().first?.profileType, .yourpodsPro)
        XCTAssertTrue(manager.currentSyncClient is YourPodsProClient)
        XCTAssertNotNil(UserDefaults.standard.data(forKey: "subscriptionUrls_\(vault.id)"))
    }

    // MARK: - A failed upload, and a long history

    /// Both promotions convert and wire the profile before they upload. When the upload then fails, the library must
    /// already be pending adds of the promoted profile: the next sync's Step 5a sends them again, and its Step 5b does not
    /// read the shows the server lacks as deleted on another device and re-file their downloads.
    func test_keepsLibraryAndRetriesUpload_whenPromotionUploadFailed() async throws {
        let library = ["https://feeds.example.com/a.xml", "https://feeds.example.com/b.xml"]
        let pendingKey = "pendingSubscriptionAdds_\(vault.id)"
        let promotions: [(name: String, run: () async throws -> Void)] = [
            ("gPodder", { [self] in
                PromotionStubProtocol.uploadStatus = 500
                let f = form(.gpodder)
                _ = try await manager.promoteVaultToSync(profile: vault, client: client(for: f), server: f, defaults: defaults)
            }),
            ("YourPods", { [self] in
                PromotionStubProtocol.status = 500
                manager.switchActiveProfile(to: vault.id)
                _ = try await manager.promoteVaultToPro(profile: vault, client: proClient(), email: "me@example.com",
                                                        baseUrl: "https://promotion-test.invalid", defaults: defaults)
            }),
        ]
        for promotion in promotions {
            PromotionStubProtocol.reset()
            defaults.set(try JSONEncoder().encode([vault]), forKey: "serverProfiles")
            manager.setSyncClient(nil, deviceId: "local")
            UserDefaults.standard.removeObject(forKey: pendingKey)
            try seedLibrary(library)
            do {
                try await promotion.run()
                XCTFail("\(promotion.name): the upload failed")
            } catch let error as PodcastManager.PromotionError {
                guard case .uploadFailed = error else { return XCTFail("\(promotion.name): expected uploadFailed, got \(error)") }
            }
            XCTAssertEqual(Set(UserDefaults.standard.stringArray(forKey: pendingKey) ?? []), Set(library),
                           "\(promotion.name): the library is pending adds of the promoted profile before the upload is tried")
        }
    }

    /// One play action per episode, every one stamped, in an order that is not the stamps' order.
    private func seedHistory(_ count: Int, feed: String, urlPadding: Int = 0) -> [String: EpisodeAction] {
        let pad = String(repeating: "x", count: urlPadding)
        var map: [String: EpisodeAction] = [:]
        for n in 1...count {
            map["g-\(n)"] = EpisodeAction(
                podcast: feed, episode: "https://media.example.com/\(pad)/ep-\(n).mp3", guid: "g-\(n)", action: "play",
                timestamp: 1_700_000_000 + (n * 37) % count, position: 100 + n, started: 0, total: 3600, device: "phone")
        }
        manager.episodeActionSync.replaceActionMap(map)
        return map
    }

    /// The `/playback/sync` items of one request body: episode address and event time.
    private func playbackItems(in body: Data) throws -> [(episodeUrl: String, clientUpdatedAt: Date?)] {
        let items = try XCTUnwrap(try JSONSerialization.jsonObject(with: body) as? [[String: Any]])
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return items.map { item in
            ((item["episode_url"] as? String) ?? "", (item["client_updated_at"] as? String).flatMap(iso.date(from:)))
        }
    }

    /// `/migrate` was one request, so a history over the server's 1 MiB body limit failed the promotion every time, and its
    /// unstamped positions could rewind another device's newer ones. `/migrate` now carries the
    /// subscriptions only, and the history goes up as Force Push sends it: `/playback/sync` chunks under 512 KiB, every
    /// action at its own observation time, oldest first.
    func test_promoteVaultToPro_splitsHistoryIntoBodiesUnder512KiB_whenHistoryIsLarge() async throws {
        manager.switchActiveProfile(to: vault.id)
        defer { manager.episodeActionSync.replaceActionMap([:]) }
        let feed = "https://feeds.example.com/history.xml"
        try seedLibrary([feed])
        let history = seedHistory(120, feed: feed, urlPadding: 4_500)
        XCTAssertGreaterThan(EpisodeActionSyncService.estimatedUploadBytes(Array(history.values)), 1 << 20,
                             "precondition: as one body, this history is over the server's limit")
        PromotionStubProtocol.migrateBody = #"{"subscriptionsCount":1,"episodeActionsCount":0}"#

        _ = try await manager.promoteVaultToPro(profile: vault, client: proClient(), email: "me@example.com",
                                                baseUrl: "https://promotion-test.invalid", defaults: defaults)

        let migrate = try XCTUnwrap(PromotionStubProtocol.bodies.first { $0.path.hasSuffix("/migrate") })
        let migrateJSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: migrate.body) as? [String: Any])
        XCTAssertEqual(migrateJSON["subscriptions"] as? [String], [feed])
        XCTAssertEqual((migrateJSON["episodeActions"] as? [Any])?.count, 0, "the history is not in /migrate's one body")
        let chunks = PromotionStubProtocol.bodies.filter { $0.path.hasSuffix("/playback/sync") }
        XCTAssertGreaterThan(chunks.count, 1)
        for chunk in chunks { XCTAssertLessThanOrEqual(chunk.body.count, 512 * 1024, "each request stays under 512 KiB") }
        let items = try chunks.flatMap { try playbackItems(in: $0.body) }
        XCTAssertEqual(Set(items.map(\.episodeUrl)), Set(history.values.map(\.episode)), "every episode, once")
        XCTAssertEqual(items.count, history.count)
        let stamps = items.compactMap(\.clientUpdatedAt)
        XCTAssertEqual(stamps.count, items.count, "every action carries its observation time")
        XCTAssertEqual(stamps, stamps.sorted(), "oldest first across the chunks, so the newest position lands last")
    }

    /// The server keeps no key that would catch a resent action. A retry after a chunk failed must
    /// send only what never landed, not the history again.
    func test_EDGE_aRetriedProPromotion_sendsOnlyTheHistoryTheServerLacks() async throws {
        manager.switchActiveProfile(to: vault.id)
        defer { manager.episodeActionSync.replaceActionMap([:]) }
        let feed = "https://feeds.example.com/history.xml"
        try seedLibrary([feed])
        let history = seedHistory(120, feed: feed)
        PromotionStubProtocol.migrateBody = #"{"subscriptionsCount":1,"episodeActionsCount":0}"#
        PromotionStubProtocol.failingPlaybackSyncs = [2]
        do {
            _ = try await manager.promoteVaultToPro(profile: vault, client: proClient(), email: "me@example.com",
                                                    baseUrl: "https://promotion-test.invalid", defaults: defaults)
            XCTFail("the second history chunk failed")
        } catch let error as PodcastManager.PromotionError {
            guard case .uploadFailed = error else { return XCTFail("expected uploadFailed, got \(error)") }
        }
        XCTAssertGreaterThan(PromotionStubProtocol.landed.count, 0, "precondition: a chunk landed before the failure")

        _ = try await manager.promoteVaultToPro(profile: vault, client: proClient(), email: "me@example.com",
                                                baseUrl: "https://promotion-test.invalid", defaults: defaults)

        let landed = PromotionStubProtocol.landed.compactMap { $0["episode_url"] as? String }
        XCTAssertEqual(landed.count, history.count, "nothing landed twice")
        XCTAssertEqual(Set(landed), Set(history.values.map(\.episode)), "and nothing is missing")
    }

    /// `/migrate` completed an unstamped play at or past its total (the server's gPodder fallback). A stamped
    /// `/playback/sync` item skips that fallback, so without an explicit `completed: true` a
    /// finished Vault episode would arrive unplayed. The promotion hands each one to the completion
    /// drain at its own observation time; an unfinished one, one with no total and one with no stamp are left out. So is one
    /// the server holds a newer row for: an older completion keeps the row's `completed`, but its position still lands by
    /// GREATEST and would jump a re-listen on another device to the end.
    func test_promoteVaultToPro_handsFinishedEpisodesToTheCompletionDrain() async throws {
        manager.switchActiveProfile(to: vault.id)
        defer {
            manager.episodeActionSync.replaceActionMap([:])
            try? FileManager.default.removeItem(at: EpisodeActionSyncService.completionOutboxFileURL(forProfile: vault.id))
        }
        let feed = "https://feeds.example.com/history.xml"
        try seedLibrary([feed])
        func play(_ guid: String, position: Int, total: Int?, stamp: Int) -> EpisodeAction {
            EpisodeAction(podcast: feed, episode: "https://media.example.com/\(guid).mp3", guid: guid, action: "play",
                          timestamp: stamp, position: position, started: 0, total: total, device: "phone")
        }
        let finished = play("finished", position: 3600, total: 3600, stamp: 1_700_000_100)
        manager.episodeActionSync.replaceActionMap([
            "finished": finished,
            "halfway": play("halfway", position: 1800, total: 3600, stamp: 1_700_000_200),
            "no-total": play("no-total", position: 3600, total: nil, stamp: 1_700_000_300),
            "no-stamp": play("no-stamp", position: 3600, total: 3600, stamp: 0),
            "relistened": play("relistened", position: 3600, total: 3600, stamp: 1_700_000_400),
        ])
        XCTAssertTrue(manager.episodeActionSync.completionOutbox.isEmpty, "precondition: the Vault profile queued nothing")
        PromotionStubProtocol.migrateBody = #"{"subscriptionsCount":1,"episodeActionsCount":0}"#
        // Restarted on another device after it was finished here.
        PromotionStubProtocol.landed = [["episode_url": "https://media.example.com/relistened.mp3",
                                         "client_updated_at": "2023-11-14T22:30:00.000Z"]]

        _ = try await manager.promoteVaultToPro(profile: vault, client: proClient(), email: "me@example.com",
                                                baseUrl: "https://promotion-test.invalid", defaults: defaults)

        let outbox = manager.episodeActionSync.completionOutbox
        XCTAssertEqual(Set(outbox.keys), ["finished"])
        let completion = try XCTUnwrap(outbox["finished"])
        XCTAssertEqual(completion.episodeUrl, finished.episode)
        XCTAssertEqual(completion.podcastUrl, feed)
        XCTAssertEqual(completion.eventTime, Date(timeIntervalSince1970: 1_700_000_100), "its own observation time, never now")
        XCTAssertEqual(completion.positionSec, 3600)
        XCTAssertEqual(completion.durationSec, 3600)
    }

    // MARK: - Hidden and starred episodes go with the library

    /// `/migrate` carries subscriptions and play history, not hidden or starred state, and a Vault profile records no
    /// pending pushes, because nothing drains them there. So the promotion hands this library's hidden and starred
    /// episodes to the YourPods drain in one write each, and the first sync sends them. Left out: an episode the
    /// server can't store (a blank audio address), and a hide or star from a show that isn't in this library.
    /// The hidden and starred sets span every profile, so a test that writes them puts back what was there.
    private func preservingHandoverGlobals() -> () -> Void {
        let globalKeys = ["hiddenEpisodeGuids", FavoriteEpisodesPersistence.guidsKey, FavoriteEpisodesPersistence.snapshotsKey,
                          "pendingHiddenPushes_\(vault.id)", "pendingFavoritePushes_\(vault.id)"]
        let priorGlobals = globalKeys.map { UserDefaults.standard.object(forKey: $0) }
        return {
            for (key, prior) in zip(globalKeys, priorGlobals) {
                if let prior { UserDefaults.standard.set(prior, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
            }
        }
    }

    func test_promoteVaultToPro_handsThisLibrarysHiddenAndStarredEpisodes_toTheFirstSyncsDrain() async throws {
        manager.switchActiveProfile(to: vault.id)
        let restore = preservingHandoverGlobals()
        defer { restore() }
        let feed = "https://feeds.example.com/handover.xml"
        let elsewhere = "https://feeds.example.com/other-library.xml"
        try seedLibrary([feed])
        let context = container.mainContext
        let show = Podcast(url: feed, title: "Handover")
        let other = Podcast(url: elsewhere, title: "Elsewhere")
        context.insert(show)
        context.insert(other)
        func episode(_ guid: String, audio: String, in podcast: Podcast) -> Episode {
            let episode = Episode(guid: guid, title: guid, audioUrl: audio, podcast: podcast)
            context.insert(episode)
            return episode
        }
        _ = episode("hidden", audio: "\(feed)/hidden.mp3", in: show)
        _ = episode("hidden-blank", audio: "  ", in: show)
        let starred = episode("starred", audio: "\(feed)/starred.mp3", in: show)
        _ = episode("plain", audio: "\(feed)/plain.mp3", in: show)
        _ = episode("other-hidden", audio: "\(elsewhere)/hidden.mp3", in: other)
        let otherStarred = episode("other-starred", audio: "\(elsewhere)/starred.mp3", in: other)
        try context.save()
        let sync: EpisodeActionSyncService = manager.episodeActionSync
        sync.applyHiddenChanges(["hidden", "hidden-blank", "other-hidden"].map { HiddenStateChange(guid: $0, hidden: true) },
                                origin: .localUserAction)
        sync.applyFavoriteChanges([starred, otherStarred].map {
            FavoriteStateChange(guid: $0.guid, favorited: true, snapshot: FavoriteEpisodeSnapshot(episode: $0))
        }, origin: .localUserAction)
        XCTAssertTrue(sync.pendingHiddenPushes().isEmpty && sync.pendingFavoritePushes().isEmpty,
                      "precondition: the Vault profile recorded nothing pending")
        PromotionStubProtocol.migrateBody = #"{"subscriptionsCount":1,"episodeActionsCount":0}"#
        let hideWrites = DefaultsWriteCounter(key: "pendingHiddenPushes_\(vault.id)")
        let starWrites = DefaultsWriteCounter(key: "pendingFavoritePushes_\(vault.id)")

        _ = try await manager.promoteVaultToPro(profile: vault, client: proClient(), email: "me@example.com",
                                                baseUrl: "https://promotion-test.invalid", defaults: defaults)
        hideWrites.stop()
        starWrites.stop()

        let hides = sync.pendingHiddenPushes()
        XCTAssertEqual(Set(hides.keys), ["hidden"])
        XCTAssertEqual(hides["hidden"]?.episodeUrl, "\(feed)/hidden.mp3")
        XCTAssertEqual(hides["hidden"]?.podcastUrl, feed)
        XCTAssertEqual(hides["hidden"]?.hidden, true)
        let stars = sync.pendingFavoritePushes()
        XCTAssertEqual(Set(stars.keys), ["starred"])
        XCTAssertEqual(stars["starred"]?.episodeUrl, "\(feed)/starred.mp3")
        XCTAssertEqual(stars["starred"]?.podcastUrl, feed)
        XCTAssertEqual(stars["starred"]?.favorited, true)
        XCTAssertEqual(hideWrites.count, 1, "one write for the whole hidden set")
        XCTAssertEqual(starWrites.count, 1, "one write for the stars")
    }

    /// Hidden and starred are keyed by bare guid, and two shows can share one. The address lookup returns
    /// every row of a guid, not whichever the fetch met first.
    func test_episodeAddresses_returnsBothRows_whenTwoPodcastsShareGuid() async throws {
        let context = container.mainContext
        let first = Podcast(url: "https://feeds.example.com/first.xml", title: "First")
        let second = Podcast(url: "https://feeds.example.com/second.xml", title: "Second")
        context.insert(first)
        context.insert(second)
        context.insert(Episode(guid: "shared", title: "1", audioUrl: "https://media.example.com/first.mp3", podcast: first))
        context.insert(Episode(guid: "shared", title: "2", audioUrl: "https://media.example.com/second.mp3", podcast: second))
        try context.save()

        let addresses = await SyncStore(container: container).episodeAddresses(forGuids: ["shared", "absent"])

        XCTAssertEqual(Set(addresses.keys), ["shared"], "a guid with no row is left out")
        XCTAssertEqual(Set((addresses["shared"] ?? []).compactMap(\.podcastUrl)), [first.url, second.url])
    }

    /// When a hidden or starred guid (with no remembered addresses) belongs to a show in the library and to one outside it,
    /// the handover sends the library's episode, whichever row the store returns first.
    func test_handover_disambiguatesSharedGuid() async throws {
        manager.switchActiveProfile(to: vault.id)
        let restore = preservingHandoverGlobals()
        defer { restore() }
        let feed = "https://feeds.example.com/handover.xml"
        let elsewhere = "https://feeds.example.com/other-library.xml"
        try seedLibrary([feed])
        let context = container.mainContext
        // The show outside the library goes in first, so a first-row-wins lookup meets its episode first.
        let other = Podcast(url: elsewhere, title: "Elsewhere")
        let show = Podcast(url: feed, title: "Handover")
        context.insert(other)
        context.insert(show)
        for guid in ["shared-hidden", "shared-starred"] {
            context.insert(Episode(guid: guid, title: guid, audioUrl: "\(elsewhere)/\(guid).mp3", podcast: other))
            context.insert(Episode(guid: guid, title: guid, audioUrl: "\(feed)/\(guid).mp3", podcast: show))
        }
        try context.save()
        let sync: EpisodeActionSyncService = manager.episodeActionSync
        sync.applyHiddenChanges([HiddenStateChange(guid: "shared-hidden", hidden: true)], origin: .localUserAction)
        sync.applyFavoriteChanges([FavoriteStateChange(guid: "shared-starred", favorited: true)], origin: .localUserAction)
        XCTAssertNil(sync.favoriteSnapshots["shared-starred"], "precondition: the star remembers no addresses")
        PromotionStubProtocol.migrateBody = #"{"subscriptionsCount":1,"episodeActionsCount":0}"#

        _ = try await manager.promoteVaultToPro(profile: vault, client: proClient(), email: "me@example.com",
                                                baseUrl: "https://promotion-test.invalid", defaults: defaults)

        XCTAssertEqual(sync.pendingHiddenPushes()["shared-hidden"]?.podcastUrl, feed)
        XCTAssertEqual(sync.pendingHiddenPushes()["shared-hidden"]?.episodeUrl, "\(feed)/shared-hidden.mp3")
        XCTAssertEqual(sync.pendingFavoritePushes()["shared-starred"]?.podcastUrl, feed)
        XCTAssertEqual(sync.pendingFavoritePushes()["shared-starred"]?.episodeUrl, "\(feed)/shared-starred.mp3")
    }

    // MARK: - The rule

    func test_neitherPromotion_syncsOnItsOwn() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("YourPods/YourPods/State/PodcastManager.swift")
        let source = try String(contentsOf: url, encoding: .utf8)
        let start = try XCTUnwrap(source.range(of: "func promoteVaultToSync("))
        let end = try XCTUnwrap(source.range(of: "enum PromotionError", range: start.upperBound..<source.endIndex))
        let bodies = source[start.lowerBound..<end.lowerBound]
        XCTAssertTrue(bodies.contains("func promoteVaultToPro("), "both functions sit between these anchors")
        XCTAssertFalse(bodies.contains("syncSubscriptions("), "the first sync is refreshAndSync's")
        XCTAssertFalse(bodies.contains("syncEpisodeActions("), "the first sync is refreshAndSync's")
    }
}
