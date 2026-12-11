import os
import XCTest
@testable import YourPods

/// In Ultra-only mode the type system, not a convention, keeps Pro sync calls off the Ultra
/// account. The facade is not a `SyncClient` and cannot be cast back to the Pro client; its file forwards only the
/// allow-listed calls and exposes no client; the resolver is the only place it is built and never hands out a sync client.
final class UltraAccountClientGuardTests: XCTestCase {

    private static let facadePath = "YourPods/YourPods/Networking/UltraAccountClient.swift"
    private static let resolverPath = "YourPods/YourPods/State/Ultra/UltraAccountResolver.swift"
    private static let productionRoots = ["YourPods/YourPods", "YourPodsWidgets", "YourPodsWatch", "YourPodsComplication"]

    /// The calls the facade may forward to its client: `UltraAPI`'s ten, the vote, `/account/ultra`, the history purge and
    /// `/auth/session`.
    private static let allowedForwards: Set<String> = [
        "unlock", "feedEpisodes", "episode", "requests", "credits", "follows", "follow", "unfollow", "clipPlayed", "showcase",
        "submitVote", "accountUltra", "deleteUltraHistory", "validateSession",
    ]
    /// The two hooks the facade installs, and nothing else it may touch on its client.
    private static let allowedHooks: Set<String> = ["accountLockHook", "rateLimitHook"]

    // MARK: - The type

    func test_theFacade_isNotASyncClient_andCannotBeCastBackToTheProClient() {
        let facade: Any = UltraAccountClient(client: YourPodsProClient(baseUrl: "https://sync.yourpods.app",
                                                                       authProvider: StubAuthProvider()))
        XCTAssertFalse(facade is any SyncClient, "the Ultra-only client must never reach setSyncClient or the orchestrator factory")
        XCTAssertNil(facade as? YourPodsProClient)
        XCTAssertNil(facade as? any GroupsSyncCapable)
        XCTAssertNil(facade as? any SavedListSyncCapable)
        XCTAssertNil(facade as? any TranslationSyncCapable)
        XCTAssertNil(facade as? any AnnotationSyncCapable)
        XCTAssertNotNil(facade as? any UltraAPI)
        XCTAssertNotNil(facade as? any UltraVoteAPI)
        XCTAssertNotNil(facade as? any UltraAccountAPI)
        XCTAssertNotNil(facade as? any YourPodsAccountAPI)
    }

    // MARK: - The facade's file

    func test_theFacadeFile_exposesNoClient_andCallsOnlyTheAllowListedMethods() throws {
        let source = try Self.source(at: Self.facadePath)
        let scan = Self.scanFacade(source)
        XCTAssertEqual(scan.declarations, ["private let client: YourPodsProClient"],
                       "`client` is declared once, private: nothing outside the facade may read it")
        XCTAssertEqual(scan.disallowed, [], "the facade may forward only the allow-listed calls")
        XCTAssertEqual(scan.forwarded, Self.allowedForwards, "every allow-listed call is forwarded, so the scan sees the file")
        XCTAssertEqual(scan.hooks, Self.allowedHooks, "the facade installs exactly the account-lock and rate-limit hooks")
        XCTAssertEqual(scan.proClientMentions, 2,
                       "the Pro client's type is named only by the stored property and the init parameter: no member returns or aliases it")
        XCTAssertEqual(scan.escapes, [],
                       "`client` appears only as its declaration, the init's `self.client = client`, and `client.<allowed member>`: it is never returned, aliased or passed on")
    }

    /// Positive control: the facade scan flags a planted sync call, a public client, and a hook outside the two.
    func test_theFacadeScan_flagsPlantedSource() {
        let planted = """
        actor UltraAccountClient {
            let client: YourPodsProClient
            func pull() async throws {
                _ = try await client.getSubscriptions(deviceId: "d")
                _ = await client.baseUrl
                // client.uploadEpisodeActions([])
                let s = "client.pushQueue("
            }
            func unlock() async throws { _ = try await client.unlock(feedUrl: "", guid: nil, enclosureUrl: nil) }
            nonisolated func hooks() { client.someOtherHook.set(nil); client.accountLockHook.set(nil) }
        }
        """
        let scan = Self.scanFacade(planted)
        XCTAssertEqual(scan.declarations, ["let client: YourPodsProClient"])
        XCTAssertEqual(scan.disallowed, ["baseUrl", "getSubscriptions", "someOtherHook"])
        XCTAssertEqual(scan.forwarded, ["unlock"])
        XCTAssertEqual(scan.hooks, ["accountLockHook"])
        XCTAssertEqual(Self.scanFacade("func raw() -> YourPodsProClient { client }").proClientMentions, 1,
                       "a member that hands the client out names its type")
    }

    /// Positive control: a bare `client` that leaves the facade is flagged even where the Pro client's type is never named.
    func test_theFacadeScan_flagsABareClientEscape_thatNamesNoProType() {
        let planted = """
        actor UltraAccountClient {
            private let client: YourPodsProClient
            init(client: YourPodsProClient) { self.client = client }
            nonisolated var raw: any SyncClient { client }
            func api() -> any UltraAPI { client }
            func alias() { let c = client; _ = c }
            func pass() { Helper.sync(client) }
            func credits() async throws -> UltraCredits { try await client.credits() }
            // return client
        }
        """
        let scan = Self.scanFacade(planted)
        XCTAssertEqual(scan.proClientMentions, 2, "precondition: the escapes name no Pro type, so the type count cannot see them")
        XCTAssertEqual(scan.escapes, [
            "line 4: nonisolated var raw: any SyncClient { client }",
            "line 5: func api() -> any UltraAPI { client }",
            "line 6: func alias() { let c = client; _ = c }",
            "line 7: func pass() { Helper.sync(client) }",
        ])
    }

    // MARK: - The resolver

    func test_theResolver_neverReturnsOrInstallsASyncClient() throws {
        let resolver = try Self.source(at: Self.resolverPath)
        XCTAssertEqual(Self.syncClientLeaks(in: resolver), [],
                       "the resolver never wires, returns or builds an orchestrator over a sync client")
        XCTAssertEqual(Self.code(resolver).matches(of: /\bYourPodsProClient\b/).count, 3,
                       "the Pro client is named by the makeClient dependency and the two `as?` casts of the wired client, nothing else")
        XCTAssertTrue(Self.constructsFacade(Self.code(resolver)), "the scan must see the facade being built")

        let constructing = try SourceScanning.swiftSources(under: Self.productionRoots)
            .filter { Self.constructsFacade(Self.code($0.text)) }
            .map(\.path)
        XCTAssertEqual(constructing, [Self.resolverPath], "the Ultra-only client is built in the resolver and nowhere else")
    }

    /// Positive control: every way of building the facade is seen, and naming its type without building one is not.
    func test_theConstructionScan_seesEveryWayToBuildTheFacade() {
        let builds = [
            "let f = UltraAccountClient(client: c)",
            "let f = UltraAccountClient.init(client: c)",
            "let f: UltraAccountClient = .init(client: c)",
            "let f : UltraAccountClient=.init(client: c)",
        ]
        for line in builds { XCTAssertTrue(Self.constructsFacade(line), line) }
        let mentions = [
            "func f() -> UltraAccountClient? { nil }",
            "if x is UltraAccountClient {}",
            "var cached: (id: String, facade: UltraAccountClient)?",
            "let f = y as? UltraAccountClient",
        ]
        for line in mentions { XCTAssertFalse(Self.constructsFacade(line), line) }
    }

    /// Positive control: the resolver scan flags each planted leak, and lets the one `wiredClient` dependency through.
    func test_theResolverScan_flagsPlantedSource() {
        let planted = """
        final class UltraAccountResolver {
            struct Dependencies {
                var wiredClient: @MainActor () -> (any SyncClient)?
            }
            func syncClient() -> (any SyncClient)? { nil }
            var current: (any SyncClient)? { nil }
            func wire() { podcast.setSyncClient(nil, deviceId: "") }
            func orchestrate() { _ = SyncOrchestratorFactory.make() }
            // func hidden() -> (any SyncClient)? { nil }
            var makeClient: @MainActor (ServerProfile) -> YourPodsProClient?
            func ultra() -> (any UltraAPI)? { wired() as? YourPodsProClient }
            func pro() -> YourPodsProClient? { nil }
            var held: YourPodsProClient?
        }
        """
        XCTAssertEqual(Self.syncClientLeaks(in: planted), [
            "line 5 names a sync client outside the wiredClient dependency",
            "line 6 names a sync client outside the wiredClient dependency",
            "line 7 calls setSyncClient",
            "line 8 names SyncOrchestratorFactory",
            "line 12 names the Pro client outside the makeClient dependency and an `as?` cast",
            "line 13 names the Pro client outside the makeClient dependency and an `as?` cast",
        ])
    }

    // MARK: - The account clients are never downcast

    /// `sessionAPI()` and `accountAPI()` hand out the Ultra-only facade typed as the account protocols only, and they reach a locked
    /// account: a downcast of what they return (to the facade, to `UltraAPI`, or any forced cast) would reach the Ultra routes through
    /// a client that ignores the lock. No production file casts anything to the facade, and no file that calls them (or the offer
    /// model's closures over them, `offerAPI()`) casts to an Ultra type or force-casts at all.
    func test_theAccountClients_areNeverDowncast_inProduction() throws {
        let sources = try SourceScanning.swiftSources(under: Self.productionRoots)
        let callers = sources.filter { Self.callsTheAccountClients(Self.code($0.text)) }.map(\.path)
        XCTAssertTrue(callers.contains(Self.resolverPath), "precondition: the scan sees the resolver")
        XCTAssertTrue(callers.contains("YourPods/YourPods/YourPodsApp.swift"), "precondition: the scan sees the app's wiring")
        XCTAssertTrue(callers.contains("YourPods/YourPods/State/UltraOfferModel.swift"), "precondition: the scan sees the offer model")
        let found = sources.flatMap { file in Self.accountClientDowncasts(in: file.text).map { "\(file.path) \($0)" } }
        XCTAssertEqual(found, [], "the account clients are never downcast")
    }

    /// Positive control: each planted cast is flagged; the orchestrator's cast of its own wired client, in a file that never calls
    /// the account clients, is not.
    func test_theDowncastScan_flagsPlantedSource() {
        let caller = """
        func offer() async throws {
            guard let api = ultraAccounts.accountAPI() else { return }
            let facade = api as? UltraAccountClient
            let ultra = ultraAccounts.sessionAPI() as? any UltraAPI
            let forced = dependencies.offerAPI() as! YourPodsProClient
            let vote = api as? any UltraVoteAPI
            let fine = api is any YourPodsAccountAPI
        }
        """
        XCTAssertEqual(Self.accountClientDowncasts(in: caller), [
            "line 3 casts to the Ultra-only facade",
            "line 3 casts to an Ultra type in a file that calls the account clients",
            "line 4 casts to an Ultra type in a file that calls the account clients",
            "line 5 force-casts in a file that calls the account clients",
            "line 6 casts to an Ultra type in a file that calls the account clients",
        ])
        let orchestrator = """
        func drain(client: any SyncClient) async {
            await outbox.drain(using: client as? any UltraAPI, boundTo: account)
            let held = other as! any UltraAPI
        }
        """
        XCTAssertEqual(Self.accountClientDowncasts(in: orchestrator), [], "a file that never calls the account clients casts its own")
        XCTAssertEqual(Self.accountClientDowncasts(in: "let f = x as? UltraAccountClient"), ["line 1 casts to the Ultra-only facade"],
                       "a cast to the facade is flagged in any file")
    }

    // MARK: - The refused call

    func test_submitSyncUnlockProof_isRefused_andSendsNothing() async {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FacadeRecordingURLProtocol.self]
        FacadeRecordingURLProtocol.reset()
        let client = YourPodsProClient(baseUrl: "https://sync.yourpods.app", authProvider: StubAuthProvider(),
                                       session: URLSession(configuration: config))
        let facade = UltraAccountClient(client: client)
        do {
            _ = try await facade.submitSyncUnlockProof(.transaction(jws: "jws"))
            XCTFail("the Ultra account's client never sends a Sync Unlock proof")
        } catch {
            XCTAssertEqual(error as? YourPodsProError, .requestCancelled)
        }
        XCTAssertEqual(FacadeRecordingURLProtocol.paths, [], "a refused call sends nothing")

        // Control: the same session does record a forwarded call, so the empty list above is not a dead recorder.
        _ = try? await facade.credits()
        XCTAssertEqual(FacadeRecordingURLProtocol.paths, ["/api/yourpods/ultra/credits"])
    }

    // MARK: - Scan helpers

    private static func source(at path: String) throws -> String {
        let url = SourceScanning.repoRoot().appendingPathComponent(path)
        return try String(contentsOf: url, encoding: .utf8)
    }

    /// `source` with comments and string literal text blanked.
    private static func code(_ source: String) -> String { String(SourceScanning.masked(source)) }

    /// What the facade's code does with `client`: its declarations, the members it reaches through `client.` (split into
    /// allow-listed forwards, hooks, and everything else), and how often it names the Pro client's type.
    private static func scanFacade(_ source: String) -> (declarations: [String], forwarded: Set<String>, hooks: Set<String>,
                                                          disallowed: [String], proClientMentions: Int, escapes: [String]) {
        let text = code(source)
        let declarations = text.matches(of: /(?:(?:private|fileprivate|nonisolated|public|internal)\s+)*(?:let|var)\s+client\s*:\s*\w+/)
            .map { String($0.output).replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression) }
        var forwarded: Set<String> = []
        var hooks: Set<String> = []
        var disallowed: Set<String> = []
        for match in text.matches(of: /\bclient\s*\.\s*([A-Za-z_][A-Za-z0-9_]*)/) {
            let member = String(match.output.1)
            if allowedForwards.contains(member) { forwarded.insert(member) }
            else if allowedHooks.contains(member) { hooks.insert(member) }
            else { disallowed.insert(member) }
        }
        let proClientMentions = text.matches(of: /\bYourPodsProClient\b/).count
        return (declarations, forwarded, hooks, disallowed.sorted(), proClientMentions, clientEscapes(in: text))
    }

    /// Every code line where a bare `client` is used other than as its declaration, the init's parameter and
    /// `self.client = client`, or `client.<allowed forward or hook>`: a return, an alias, an argument, a disallowed member.
    private static func clientEscapes(in code: String) -> [String] {
        let members = (allowedForwards.union(allowedHooks)).sorted().joined(separator: "|")
        let allowed = [
            #"\b(?:let|var)\s+client\s*:"#,
            #"\binit\s*\(\s*client\s*:"#,
            #"\bself\s*\.\s*client\s*=\s*client\b"#,
            #"\bclient\s*\.\s*(?:"# + members + #")\b"#,
        ]
        return code.components(separatedBy: "\n").enumerated().compactMap { index, line in
            let rest = allowed.reduce(line) { $0.replacingOccurrences(of: $1, with: " ", options: .regularExpression) }
            guard rest.range(of: #"\bclient\b"#, options: .regularExpression) != nil else { return nil }
            return "line \(index + 1): \(line.trimmingCharacters(in: .whitespaces))"
        }
    }

    /// Whether `code` calls the resolver's account clients, or the offer model's closures over them.
    private static func callsTheAccountClients(_ code: String) -> Bool {
        code.range(of: #"\b(?:sessionAPI|accountAPI|offerAPI)\s*\(\s*\)"#, options: .regularExpression) != nil
    }

    /// Every code line of `source` that downcasts in a way that could reach the Ultra routes through an account client: a cast to
    /// `UltraAccountClient` anywhere, and in a file that calls the account clients any cast to an `Ultra…` type or any `as!`.
    private static func accountClientDowncasts(in source: String) -> [String] {
        let text = code(source)
        let caller = callsTheAccountClients(text)
        var out: [String] = []
        for (index, line) in text.components(separatedBy: "\n").enumerated() {
            let number = index + 1
            if line.range(of: #"\bas\s*[?!]\s*(?:any\s+)?UltraAccountClient\b"#, options: .regularExpression) != nil {
                out.append("line \(number) casts to the Ultra-only facade")
            }
            guard caller else { continue }
            if line.range(of: #"\bas\s*\?\s*(?:any\s+)?Ultra\w*"#, options: .regularExpression) != nil {
                out.append("line \(number) casts to an Ultra type in a file that calls the account clients")
            }
            if line.range(of: #"\bas\s*!"#, options: .regularExpression) != nil {
                out.append("line \(number) force-casts in a file that calls the account clients")
            }
        }
        return out
    }

    /// Whether `code` builds an `UltraAccountClient`: `UltraAccountClient(…)`, `UltraAccountClient.init(…)`, or
    /// `: UltraAccountClient = .init(…)`.
    private static func constructsFacade(_ code: String) -> Bool {
        code.range(of: #"\bUltraAccountClient\s*(?:\(|\.\s*init\b)|:\s*UltraAccountClient\s*="#,
                   options: .regularExpression) != nil
    }

    /// Every line of the resolver's code that could hand out or wire a sync client. `SyncClient` may be named only in the
    /// `wiredClient` dependency, the closure that reads today's wired client; `YourPodsProClient` only in the `makeClient`
    /// dependency and an `as?` cast of the wired client.
    private static func syncClientLeaks(in source: String) -> [String] {
        let lines = code(source).components(separatedBy: "\n")
        var out: [String] = []
        for (index, line) in lines.enumerated() {
            let number = index + 1
            if line.range(of: #"\bSyncClient\b"#, options: .regularExpression) != nil,
               line.range(of: #"^\s*var\s+wiredClient\s*:\s*@MainActor\s*\(\)\s*->\s*\(any\s+SyncClient\)\?\s*$"#,
                          options: .regularExpression) == nil {
                out.append("line \(number) names a sync client outside the wiredClient dependency")
            }
            // The Pro client may be named only by the makeClient dependency and an `as?` cast of the wired client.
            let proRest = line
                .replacingOccurrences(of: #"^\s*var\s+makeClient\s*:\s*@MainActor\s*\(ServerProfile\)\s*->\s*YourPodsProClient\?\s*$"#,
                                      with: "", options: .regularExpression)
                .replacingOccurrences(of: #"\bas\?\s*YourPodsProClient\b"#, with: "", options: .regularExpression)
            if proRest.range(of: #"\bYourPodsProClient\b"#, options: .regularExpression) != nil {
                out.append("line \(number) names the Pro client outside the makeClient dependency and an `as?` cast")
            }
            if line.contains("setSyncClient") { out.append("line \(number) calls setSyncClient") }
            if line.contains("SyncOrchestratorFactory") { out.append("line \(number) names SyncOrchestratorFactory") }
        }
        return out
    }
}

/// Records the path of every request and answers 200 `{}`: proves which calls left the device.
private final class FacadeRecordingURLProtocol: URLProtocol {
    static let recorded = OSAllocatedUnfairLock<[String]>(initialState: [])
    static var paths: [String] { recorded.withLock { $0 } }
    static func reset() { recorded.withLock { $0.removeAll() } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let path = request.url?.path ?? ""
        Self.recorded.withLock { $0.append(path) }
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("{}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
