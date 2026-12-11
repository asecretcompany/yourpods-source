import XCTest
import os
@testable import YourPods

final class ShareLinkBuilderTests: XCTestCase {
    private func request() -> ShareRequest {
        ShareRequest(kind: .episode, podcastUrl: "https://f/show.xml",
                     episodeUrl: "https://cdn/ep.mp3", episodeGuid: "g1", startSec: nil,
                     episodeTitle: "Ep 1", podcastTitle: "Show", episodeLink: "https://site/ep1")
    }

    func test_richLink_whenTokenAndCreateSucceed() async throws {
        let builder = ShareLinkBuilder(
            tokenProvider: FakeAppCheckTokenProvider(result: .success("tok")),
            client: FakeShareClient(result: .success(URL(string: "https://share.yourpods.app/s/abc")!)))
        let items = try await builder.makeItems(for: request()).sharedItems
        XCTAssertTrue(items.contains { ($0 as? URL)?.host == "share.yourpods.app" })
    }

    func test_fallback_whenTokenUnavailable() async throws {
        let builder = ShareLinkBuilder(
            tokenProvider: FakeAppCheckTokenProvider(result: .failure(AppCheckTokenError.unavailable)),
            client: FakeShareClient(result: .failure(ShareClientError.badResponse)))
        let items = try await builder.makeItems(for: request()).sharedItems
        XCTAssertFalse(items.contains { ($0 as? URL)?.host == "share.yourpods.app" })
        XCTAssertTrue(items.contains { ($0 as? URL)?.absoluteString == "https://site/ep1" })
    }

    func test_retriesOnceOnAppCheckInvalid_thenFallback() async throws {
        let client = FakeShareClient(result: .failure(ShareClientError.appCheckInvalid))
        let builder = ShareLinkBuilder(
            tokenProvider: FakeAppCheckTokenProvider(result: .success("tok")), client: client)
        let items = try await builder.makeItems(for: request()).sharedItems
        XCTAssertEqual(client.createCallCount, 2)
        XCTAssertFalse(items.contains { ($0 as? URL)?.host == "share.yourpods.app" })
    }

    func test_doesNotRetryOnAppNotAllowed() async {
        let client = FakeShareClient(result: .failure(ShareClientError.appNotAllowed))
        let builder = ShareLinkBuilder(
            tokenProvider: FakeAppCheckTokenProvider(result: .success("tok")), client: client)
        _ = await builder.makeItems(for: request())
        XCTAssertEqual(client.createCallCount, 1)
    }

    // MARK: - Pro-user auth path

    func test_proUser_usesAuthenticatedShare() async throws {
        let client = FakeShareClient(
            result: .success(URL(string: "https://share.yourpods.app/s/abc")!))
        let builder = ShareLinkBuilder(
            tokenProvider: FakeAppCheckTokenProvider(result: .success("tok")),
            client: client,
            authProvider: FakeAuthProvider(token: "jwt-123"))
        let items = try await builder.makeItems(for: request()).sharedItems
        XCTAssertTrue(items.contains { ($0 as? URL)?.host == "share.yourpods.app" })
        XCTAssertGreaterThan(client.authenticatedCallCount, 0, "Should use authenticated path")
        XCTAssertEqual(client.createCallCount, 0, "Should NOT use App Check path")
    }

    func test_proUser_fallsBackToAppCheckOnAuthFailure() async throws {
        let client = FakeShareClient(
            result: .success(URL(string: "https://share.yourpods.app/s/abc")!))
        let builder = ShareLinkBuilder(
            tokenProvider: FakeAppCheckTokenProvider(result: .success("tok")),
            client: client,
            authProvider: FakeAuthProvider(token: nil))  // Auth fails
        let items = try await builder.makeItems(for: request()).sharedItems
        XCTAssertTrue(items.contains { ($0 as? URL)?.host == "share.yourpods.app" })
        XCTAssertEqual(client.createCallCount, 1, "Should fall back to App Check path")
    }

    func test_nonProUser_usesAppCheckPath() async throws {
        let client = FakeShareClient(
            result: .success(URL(string: "https://share.yourpods.app/s/abc")!))
        let builder = ShareLinkBuilder(
            tokenProvider: FakeAppCheckTokenProvider(result: .success("tok")),
            client: client)  // No authProvider
        let items = try await builder.makeItems(for: request()).sharedItems
        XCTAssertTrue(items.contains { ($0 as? URL)?.host == "share.yourpods.app" })
        XCTAssertEqual(client.createCallCount, 1)
        XCTAssertEqual(client.authenticatedCallCount, 0)
    }

    // MARK: - Ultra-only mode: an ordinary share is not tied to the YourPods account

    /// The three kinds of ordinary share, each through its own entry point: an episode at a moment, a podcast, a note.
    @MainActor
    private func shareOneOfEachOrdinaryKind(with builder: ShareLinkBuilder) async {
        let podcast = ShareRequest(kind: .podcast, podcastUrl: "https://f/show.xml", episodeUrl: nil, episodeGuid: nil,
                                   startSec: nil, episodeTitle: nil, podcastTitle: "Show", episodeLink: "https://site")
        let note = NoteShareRequest(annotation: Annotation(
            episodeUrl: "https://cdn/ep.mp3", podcastUrl: "https://f/show.xml", episodeGuid: "g1", timestampSec: 42,
            noteText: "A thought", transcriptText: nil, podcastTitle: "Show", episodeTitle: "Ep 1"))
        _ = await builder.makeItems(for: request())
        _ = await builder.makeItems(for: podcast)
        _ = await builder.makeNoteItems(for: note)
    }

    @MainActor
    func test_anOrdinaryShare_inUltraOnlyMode_takesTheDevicePath_neverTheAccount() async throws {
        let client = FakeShareClient(result: .success(Self.shareURL))
        let builder = ShareLinkBuilder(tokenProvider: FakeAppCheckTokenProvider(result: .success("tok")), client: client,
                                       authProvider: FakeAuthProvider(token: "jwt-123"), signsOrdinaryShares: { false })
        let items = try await builder.makeItems(for: request()).sharedItems
        XCTAssertTrue(items.contains { ($0 as? URL)?.host == "share.yourpods.app" }, "the share still mints its link, on the device allowance")
        XCTAssertEqual(client.authenticatedCallCount, 0, "a signed-in Firebase session is not used while the account is for Ultra only")
        XCTAssertEqual(client.createCallCount, 1, "the App Check (device) path, as for a gPodder or Vault listener with no account")

        // Every ordinary entry point asks the same question, so none of them signs.
        let rest = FakeShareClient(result: .success(Self.shareURL))
        await shareOneOfEachOrdinaryKind(with: ShareLinkBuilder(
            tokenProvider: FakeAppCheckTokenProvider(result: .success("tok")), client: rest,
            authProvider: FakeAuthProvider(token: "jwt-123"), signsOrdinaryShares: { false }))
        XCTAssertEqual([rest.authenticatedCallCount, rest.createCallCount], [0, 3], "an episode, a podcast and a note")
    }

    @MainActor
    func test_anOrdinaryShare_withTheModeAbsent_isSignedAsToday() async throws {
        let signedIn = FakeAuthProvider(token: "jwt-123")
        let rows: [(name: String, builder: (FakeShareClient) -> ShareLinkBuilder)] = [
            ("the default closure", { ShareLinkBuilder(tokenProvider: FakeAppCheckTokenProvider(result: .success("tok")),
                                                       client: $0, authProvider: signedIn) }),
            ("a closure that says yes", { ShareLinkBuilder(tokenProvider: FakeAppCheckTokenProvider(result: .success("tok")),
                                                           client: $0, authProvider: signedIn, signsOrdinaryShares: { true }) }),
        ]
        for row in rows {
            let client = FakeShareClient(result: .success(Self.shareURL))
            let items = try await row.builder(client).makeItems(for: request()).sharedItems
            XCTAssertTrue(items.contains { ($0 as? URL)?.host == "share.yourpods.app" }, row.name)
            XCTAssertEqual(client.authenticatedCallCount, 1, "\(row.name): signed, on the 25/day allowance")
            XCTAssertEqual(client.createCallCount, 0, "\(row.name): and never the App Check path")
            let rest = FakeShareClient(result: .success(Self.shareURL))
            await shareOneOfEachOrdinaryKind(with: row.builder(rest))
            XCTAssertEqual([rest.authenticatedCallCount, rest.createCallCount], [3, 0], "\(row.name): an episode, a podcast and a note")
        }
    }

    func test_aClipShare_inUltraOnlyMode_stillUsesTheSession() async throws {
        let client = FakeShareClient(result: .success(Self.shareURL))
        let builder = ShareLinkBuilder(tokenProvider: FakeAppCheckTokenProvider(result: .success("tok")), client: client,
                                       authProvider: FakeAuthProvider(token: "jwt-123"), signsOrdinaryShares: { false })
        _ = try await builder.makeClipItems(for: try clipRequest())
        XCTAssertEqual(client.authenticatedCallCount, 1, "a moment or topic is an Ultra action: it is signed")
        XCTAssertEqual(client.authenticatedPayloads.first?.clipId, "ultra-topic:t1")
        XCTAssertEqual(client.createCallCount, 0, "and never reaches the App Check path")
    }

    /// The mode can be set or cleared while the app runs, so the builder asks at every share and never keeps the answer.
    func test_theMode_isReadAtEveryShare_notWhenTheBuilderIsMade() async throws {
        let signs = OSAllocatedUnfairLock(initialState: false)
        let client = FakeShareClient(result: .success(Self.shareURL))
        let builder = ShareLinkBuilder(tokenProvider: FakeAppCheckTokenProvider(result: .success("tok")), client: client,
                                       authProvider: FakeAuthProvider(token: "jwt-123"),
                                       signsOrdinaryShares: { signs.withLock { $0 } })
        var counts: [[Int]] = []
        for answer in [false, true, false] {
            signs.withLock { $0 = answer }
            _ = await builder.makeItems(for: request())
            counts.append([client.authenticatedCallCount, client.createCallCount])
        }
        XCTAssertEqual(counts, [[0, 1], [1, 1], [1, 2]], "device, signed, device: each share follows the mode as it stood")
    }

    // MARK: - Ultra-only mode: where the app assigns the builder

    /// What is wrong with how `source` (YourPodsApp.swift) assigns `ShareLinkBuilder.shared`; empty when it is right. The
    /// assignment must appear once, carry `signsOrdinaryShares:`, sit directly in `if attachesSyncProfile` (so every profile gets
    /// it, Vault and gPodder included, not only a YourPods one), and not inside a `.yourpodsPro` branch.
    private static func sharedBuilderAssignmentProblems(in source: String) -> [String] {
        let text = SourceScanning.masked(source)
        let sites = SourceScanning.indices(of: "ShareLinkBuilder.shared =", in: text)
        guard sites.count == 1, let site = sites.first else { return ["`ShareLinkBuilder.shared =` appears \(sites.count) times, not once"] }
        var problems: [String] = []
        guard let open = text[site...].firstIndex(of: "("), let close = SourceScanning.matching(text, open: open) else {
            return ["the assignment has no call"]
        }
        if !String(text[open...close]).contains("signsOrdinaryShares:") { problems.append("the call does not carry `signsOrdinaryShares:`") }
        // The braces that enclose the assignment, outermost first, and the words that head each one.
        var stack: [Int] = []
        for index in 0..<site {
            if text[index] == "{" { stack.append(index) } else if text[index] == "}" { _ = stack.popLast() }
        }
        let heads = stack.map { brace -> String in
            var start = brace
            while start > 0, !["{", "}", ";"].contains(text[start - 1]) { start -= 1 }
            return String(text[start..<brace]).filter { !$0.isWhitespace }
        }
        if heads.contains(where: { $0.contains(".yourpodsPro") }) { problems.append("the assignment is inside a `.yourpodsPro` branch") }
        if heads.last?.hasSuffix("ifattachesSyncProfile") != true {
            problems.append("the assignment is not directly inside `if attachesSyncProfile` (innermost: \(heads.last ?? "none"))")
        }
        return problems
    }

    func test_theApp_assignsTheShareBuilderOnce_forEveryProfile_withTheModeClosure() throws {
        let url = SourceScanning.repoRoot().appendingPathComponent("YourPods/YourPods/YourPodsApp.swift")
        let source = try String(contentsOf: url, encoding: .utf8)
        XCTAssertEqual(Self.sharedBuilderAssignmentProblems(in: source), [])
        // The closure asks the resolver on the main actor, as the design reads the mode.
        let flat = String(SourceScanning.masked(source, keepStrings: true)).filter { !$0.isWhitespace }
        XCTAssertTrue(flat.contains("signsOrdinaryShares:{awaitMainActor.run{ultraAccounts.ultraOnlyAccount==nil}}"),
                      "the builder asks the resolver whether the Ultra-only mode is in effect")
    }

    /// The control for the scan above: it flags the forms it exists for, and passes the right one.
    func test_theShareBuilderScan_flagsTheFormsItIsFor() {
        let right = "init() { if attachesSyncProfile { ShareLinkBuilder.shared = ShareLinkBuilder(a: b, signsOrdinaryShares: { true }) } }"
        let inProBranch = """
            init() { if attachesSyncProfile, let active = x { if let c = y { if active.profileType == .yourpodsPro {
                ShareLinkBuilder.shared = ShareLinkBuilder(a: b, signsOrdinaryShares: { true }) } } } }
            """
        let unscoped = "init() { ShareLinkBuilder.shared = ShareLinkBuilder(a: b, signsOrdinaryShares: { true }) }"
        let rows: [(name: String, source: String, problems: Int)] = [
            ("the right form", right, 0),
            ("no closure", right.replacingOccurrences(of: ", signsOrdinaryShares: { true }", with: ""), 1),
            ("inside the `.yourpodsPro` branch (what it was)", inProBranch, 2),
            ("not inside `if attachesSyncProfile`", unscoped, 1),
            ("twice", right + right, 1),
            ("none", "init() { }", 1),
            ("only in a comment", "// ShareLinkBuilder.shared = ShareLinkBuilder(a: b, signsOrdinaryShares: { true })", 1),
        ]
        for row in rows {
            XCTAssertEqual(Self.sharedBuilderAssignmentProblems(in: row.source).count, row.problems, row.name)
        }
    }

    // MARK: - Clip share: Bearer only, timestamp fallback

    private static let shareURL = URL(string: "https://share.yourpods.app/s/clip1")!

    private func topicRun() throws -> UltraRun {
        let clip = try XCTUnwrap(QueueClip(
            id: "ultra-topic:t1", title: "The whole topic", startSec: 100, endSec: 420,
            parts: [QueueClipPart(startSec: 100, endSec: 160), QueueClipPart(startSec: 300, endSec: 420)],
            episodeGuid: "ep-guid"))
        return try XCTUnwrap(UltraRun(queueClip: clip))
    }

    private func source(guid: String = "ep-guid", audioUrl: String = "https://cdn/ep.mp3",
                        podcastUrl: String = "https://f/show.xml") -> UltraRunSource {
        UltraRunSource(episodeGuid: guid, podcastUrl: podcastUrl, audioUrl: audioUrl, episodeTitle: "Ep 1",
                       podcastTitle: "Show", artworkUrl: nil, durationSeconds: 7200)
    }

    private func clipRequest(source: UltraRunSource? = nil) throws -> ClipShareRequest {
        ClipShareRequest(run: try topicRun(), source: source ?? self.source(), episodeLink: "https://site/ep1")
    }

    func test_clipRequest_isTheOuterBounds_andTheFirstPartsStartIsTheFallback() throws {
        let request = try clipRequest()
        XCTAssertEqual(request.clipId, "ultra-topic:t1")
        XCTAssertEqual(request.startSec, 100)
        XCTAssertEqual(request.endSec, 420)
        XCTAssertEqual(request.fallbackStartSec, 100)
        XCTAssertEqual(request.podcastUrl, "https://f/show.xml")
        XCTAssertEqual(request.episodeUrl, "https://cdn/ep.mp3")
        XCTAssertEqual(request.episodeGuid, "ep-guid")
    }

    func test_clipShare_neverCallsTheAppCheckPath() async throws {
        let outcomes: [(name: String, result: Result<URL, Error>, auth: FakeAuthProvider)] = [
            ("the Bearer call succeeds", .success(Self.shareURL), FakeAuthProvider(token: "jwt")),
            ("the Bearer call throws", .failure(ShareClientError.rejected(400)), FakeAuthProvider(token: "jwt")),
            ("a 401 from the Bearer call", .failure(ShareClientError.appCheckInvalid), FakeAuthProvider(token: "jwt")),
            ("no session", .success(Self.shareURL), FakeAuthProvider(token: nil)),
        ]
        for outcome in outcomes {
            let client = FakeShareClient(result: .success(Self.shareURL), authenticatedResult: outcome.result)
            let provider = FakeAppCheckTokenProvider(result: .success("tok"))
            let builder = ShareLinkBuilder(tokenProvider: provider, client: client, authProvider: outcome.auth)
            _ = await builder.makeClipItems(for: try clipRequest())
            XCTAssertEqual(client.createCallCount, 0, "\(outcome.name): a clip share never reaches createShare(_:token:)")
        }
        let client = FakeShareClient(result: .success(Self.shareURL))
        _ = await ShareLinkBuilder(tokenProvider: FakeAppCheckTokenProvider(result: .success("tok")), client: client)
            .makeClipItems(for: try clipRequest())
        XCTAssertEqual(client.createCallCount, 0, "no auth provider at all")
    }

    func test_clipShare_failure_fallsBackToTheTimestampAtTheFirstPart() async throws {
        let at100 = "🎧 I'm at \(PlayerManager.formatTimestamp(100)) in Ep 1 — Show"
        let cases: [(name: String, result: Result<URL, Error>, auth: String?, source: UltraRunSource, bearerCalls: Int)] = [
            ("400 clip_not_found", .failure(ShareClientError.rejected(400)), "jwt", source(), 1),
            // Both 429 forms (per-IP plain text, daily JSON) reach here as `.rejected(429)`; telling them apart is ShareClient's decode.
            ("429, either form", .failure(ShareClientError.rejected(429)), "jwt", source(), 1),
            ("a thrown network error", .failure(URLError(.notConnectedToInternet)), "jwt", source(), 1),
            ("an unparseable answer", .failure(ShareClientError.badResponse), "jwt", source(), 1),
            ("no session", .success(Self.shareURL), nil, source(), 0),
            ("neither an episode url nor a guid", .success(Self.shareURL), "jwt", source(guid: "", audioUrl: ""), 0),
            ("no podcast url", .success(Self.shareURL), "jwt", source(podcastUrl: ""), 0),
        ]
        for c in cases {
            let client = FakeShareClient(result: .success(Self.shareURL), authenticatedResult: c.result)
            let builder = ShareLinkBuilder(tokenProvider: FakeAppCheckTokenProvider(result: .success("tok")),
                                           client: client, authProvider: FakeAuthProvider(token: c.auth))
            let items = try await builder.makeClipItems(for: try clipRequest(source: c.source)).sharedItems
            XCTAssertEqual(items.first as? String, at100, c.name)
            XCTAssertEqual((items.last as? URL)?.absoluteString, "https://site/ep1", c.name)
            XCTAssertFalse(items.contains { ($0 as? URL)?.host == "share.yourpods.app" }, c.name)
            XCTAssertEqual(client.authenticatedCallCount, c.bearerCalls, "\(c.name): exactly one Bearer call, never a retry")
        }
    }

    /// A session that says it is signed in but cannot mint a token (expired, refresh failed).
    private struct TokenFailingAuthProvider: AuthProvider, @unchecked Sendable {
        func signIn(email: String, password: String) async throws -> String { "" }
        func createUser(email: String, password: String) async throws -> String { "" }
        func getValidToken() async throws -> String { throw AuthProviderError.notAuthenticated }
        func signOut() async {}
        var isAuthenticated: Bool { true }
        var currentUserEmail: String? { nil }
    }

    func test_clipShare_tokenFailure_makesNoCall_andFallsBackToTheTimestamp() async throws {
        let client = FakeShareClient(result: .success(Self.shareURL))
        let builder = ShareLinkBuilder(tokenProvider: FakeAppCheckTokenProvider(result: .success("tok")),
                                       client: client, authProvider: TokenFailingAuthProvider())
        let items = try await builder.makeClipItems(for: try clipRequest()).sharedItems
        XCTAssertEqual(items.first as? String, "🎧 I'm at \(PlayerManager.formatTimestamp(100)) in Ep 1 — Show")
        XCTAssertEqual((items.last as? URL)?.absoluteString, "https://site/ep1")
        XCTAssertEqual(client.authenticatedCallCount, 0, "no token, no Bearer call")
        XCTAssertEqual(client.createCallCount, 0, "and never the App Check path")
    }

    func test_clipShare_richText() async throws {
        let client = FakeShareClient(result: .failure(ShareClientError.badResponse),
                                     authenticatedResult: .success(Self.shareURL))
        let builder = ShareLinkBuilder(tokenProvider: FakeAppCheckTokenProvider(result: .success("tok")),
                                       client: client, authProvider: FakeAuthProvider(token: "jwt"))
        let items = try await builder.makeClipItems(for: try clipRequest()).sharedItems
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(items.first as? String,
                       "🎧 The whole topic — Ep 1 (\(QueueClipText.range(startSec: 100, endSec: 420))) — Show")
        XCTAssertEqual(items.last as? URL, Self.shareURL)
        let payload = try XCTUnwrap(client.authenticatedPayloads.first)
        XCTAssertEqual(payload.clipId, "ultra-topic:t1")
        XCTAssertEqual(payload.startSec, 100)
        XCTAssertEqual(payload.kind, .episode)
        XCTAssertEqual(payload.podcastUrl, "https://f/show.xml")
        XCTAssertEqual(payload.episodeUrl, "https://cdn/ep.mp3")
        XCTAssertEqual(payload.episodeGuid, "ep-guid")
    }

    // MARK: - Private feeds

    @MainActor
    func test_privateFeed_neverReachesTheShareServer_onAnyPath() async throws {
        let cases: [(name: String, feed: String, presence: FeedCredentialPresence)] = [
            ("stored credentials", "https://f/show.xml", .present),
            ("the Keychain could not answer", "https://f/show.xml", .unknown),
            ("a membership word in the path", "https://f/premium/show.xml", .absent),
            ("a user name in the feed URL", "https://u:p@f/show.xml", .absent),
            ("a paid-feed host", "https://www.patreon.com/rss/someshow", .absent),
        ]
        let run = try topicRun()
        for c in cases {
            let client = FakeShareClient(result: .success(Self.shareURL), authenticatedResult: .success(Self.shareURL))
            let builder = ShareLinkBuilder(tokenProvider: FakeAppCheckTokenProvider(result: .success("tok")), client: client,
                                           authProvider: FakeAuthProvider(token: "jwt"), feedCredentialPresence: { _ in c.presence })
            let share = ShareRequest(kind: .episode, podcastUrl: c.feed, episodeUrl: "https://cdn/ep.mp3", episodeGuid: "g1",
                                     startSec: 42, episodeTitle: "Ep 1", podcastTitle: "Show", episodeLink: nil)
            _ = await builder.makeItems(for: share)
            _ = await builder.makeClipItems(for: ClipShareRequest(run: run, source: source(podcastUrl: c.feed), episodeLink: nil))
            let note = Annotation(episodeUrl: "https://cdn/ep.mp3", podcastUrl: c.feed, episodeGuid: "g1", timestampSec: 42,
                                  noteText: "n", podcastTitle: "Show", episodeTitle: "Ep 1")
            let noteOutcome = await builder.makeNoteItems(for: NoteShareRequest(annotation: note))
            XCTAssertEqual(client.createCallCount + client.authenticatedCallCount, 0, "\(c.name): an address reached the share server")
            XCTAssertTrue(noteOutcome.isRefusal, "\(c.name): a note on a private feed with no public page is refused, not shared")
        }
        // Control: a public feed with no stored credential keeps its rich link.
        let client = FakeShareClient(result: .success(Self.shareURL))
        let builder = ShareLinkBuilder(tokenProvider: FakeAppCheckTokenProvider(result: .success("tok")), client: client,
                                       feedCredentialPresence: { _ in .absent })
        _ = await builder.makeItems(for: request())
        XCTAssertEqual(client.createCallCount, 1)
    }

    func test_plainFallback_neverSharesTheEnclosure_orAPrivateFeedsAddress() async throws {
        let cases: [(name: String, request: ShareRequest, expectedURL: String?)] = [
            ("episode", ShareRequest(kind: .episode, podcastUrl: "https://f/show.xml", episodeUrl: "https://cdn/ep.mp3?token=t",
                                     episodeGuid: "g1", startSec: nil, episodeTitle: "Ep 1", podcastTitle: "Show", episodeLink: nil), nil),
            ("position", ShareRequest(kind: .episode, podcastUrl: "https://f/show.xml", episodeUrl: "https://cdn/ep.mp3?token=t",
                                      episodeGuid: "g1", startSec: 60, episodeTitle: "Ep 1", podcastTitle: "Show", episodeLink: nil), nil),
            ("public podcast keeps its feed", ShareRequest(kind: .podcast, podcastUrl: "https://f/show.xml", episodeUrl: nil,
                                             episodeGuid: nil, startSec: nil, episodeTitle: nil, podcastTitle: "Show", episodeLink: nil),
             "https://f/show.xml"),
        ]
        for c in cases {
            let builder = ShareLinkBuilder(tokenProvider: FakeAppCheckTokenProvider(result: .failure(AppCheckTokenError.unavailable)),
                                           client: FakeShareClient(result: .failure(ShareClientError.badResponse)),
                                           feedCredentialPresence: { _ in .absent })
            let items = try await builder.makeItems(for: c.request).sharedItems
            XCTAssertEqual(items.compactMap { ($0 as? URL)?.absoluteString }, c.expectedURL.map { [$0] } ?? [], c.name)
        }
        // A private podcast with no website is refused: never its feed, never a share with no link.
        let privatePodcast = ShareRequest(kind: .podcast, podcastUrl: "https://f/premium/show.xml", episodeUrl: nil, episodeGuid: nil,
                                          startSec: nil, episodeTitle: nil, podcastTitle: "Show", episodeLink: nil)
        let builder = ShareLinkBuilder(tokenProvider: FakeAppCheckTokenProvider(result: .failure(AppCheckTokenError.unavailable)),
                                       client: FakeShareClient(result: .failure(ShareClientError.badResponse)),
                                       feedCredentialPresence: { _ in .absent })
        let podcastOutcome = await builder.makeItems(for: privatePodcast)
        XCTAssertTrue(podcastOutcome.isRefusal, "private podcast: \(podcastOutcome)")
        // The clip share's timestamp fallback, for a private feed with no episode page: refused, never the enclosure.
        let clipBuilder = ShareLinkBuilder(tokenProvider: FakeAppCheckTokenProvider(result: .success("tok")),
                                           client: FakeShareClient(result: .success(Self.shareURL)),
                                           authProvider: FakeAuthProvider(token: "jwt"), feedCredentialPresence: { _ in .present })
        let clipOutcome = await clipBuilder.makeClipItems(
            for: ClipShareRequest(run: try topicRun(), source: source(audioUrl: "https://cdn/ep.mp3?token=t"), episodeLink: nil))
        XCTAssertTrue(clipOutcome.isRefusal, "clip fallback: \(clipOutcome)")
    }

    // MARK: - Server refusal: private_feed

    /// The server's rule can call a feed private that iOS's own rule passes. Its refusal is final: no App Check retry after a
    /// refused Bearer call (each try spends one of the day's shares), and the feed is private from then on, on every kind of
    /// share: its public page or nothing, never the feed, the enclosure or a page that is private itself.
    @MainActor
    func test_privateFeedRefusal_isFinal_andTheFeedIsPrivateFromThenOn() async {
        let refusal: [(name: String, auth: FakeAuthProvider?)] = [("Bearer", FakeAuthProvider(token: "jwt")), ("App Check", nil)]
        let links: [(link: String?, shared: String?)] = [
            (nil, nil), (Self.publicPage, Self.publicPage), ("https://show.example/ep1?token=t", nil),
        ]
        for r in refusal {
            for kind in ShareKindCase.allCases {
                for l in links {
                    let name = "\(r.name), \(kind), page \(l.link ?? "none")"
                    let client = FakeShareClient(result: .failure(ShareClientError.privateFeed))
                    let builder = ShareLinkBuilder(tokenProvider: FakeAppCheckTokenProvider(result: .success("tok")), client: client,
                                                   authProvider: r.auth, feedCredentialPresence: { _ in .absent })
                    let outcome = await builder.makeItems(
                        for: shareRequest(kind, feed: "https://f/show.xml", enclosure: Self.enclosure, link: l.link))
                    XCTAssertEqual(client.createCallCount + client.authenticatedCallCount, 1, "\(name): the refusal was retried")
                    assertShares(outcome, onlyPage: l.shared, kind: kind, name)
                }
            }
            let client = FakeShareClient(result: .failure(ShareClientError.privateFeed))
            let builder = ShareLinkBuilder(tokenProvider: FakeAppCheckTokenProvider(result: .success("tok")), client: client,
                                           authProvider: r.auth, feedCredentialPresence: { _ in .absent })
            let note = Annotation(episodeUrl: "https://cdn/ep.mp3", podcastUrl: "https://f/show.xml", episodeGuid: "g1",
                                  timestampSec: 42, noteText: "n", podcastTitle: "Show", episodeTitle: "Ep 1")
            let noteOutcome = await builder.makeNoteItems(for: NoteShareRequest(annotation: note))
            XCTAssertTrue(noteOutcome.isRefusal, "\(r.name): the note share fell back to the enclosure or the text alone")
        }
        // Control: another refusal keeps today's behaviour, App Check retry after Bearer and the public feed in the fallback.
        let podcast = shareRequest(.podcast, feed: "https://f/show.xml", enclosure: Self.enclosure, link: nil)
        let client = FakeShareClient(result: .failure(ShareClientError.rejected(400)))
        let builder = ShareLinkBuilder(tokenProvider: FakeAppCheckTokenProvider(result: .success("tok")), client: client,
                                       authProvider: FakeAuthProvider(token: "jwt"), feedCredentialPresence: { _ in .absent })
        let outcome = await builder.makeItems(for: podcast)
        XCTAssertEqual(client.authenticatedCallCount + client.createCallCount, 2)
        XCTAssertEqual(((try? outcome.sharedItems) ?? []).compactMap { ($0 as? URL)?.absoluteString }, ["https://f/show.xml"],
                       "control keeps the feed")
    }

    // MARK: - Private and paid feeds: their public page, or nothing

    private static let publicPage = "https://show.example/ep1"
    private static let enclosure = "https://cdn/ep.mp3"

    /// Every way a feed is private to the share gate, each with the enclosure address its request carries. A feed private
    /// only by its enclosure (`byEnclosure`) is not private to a podcast share, which carries no enclosure.
    private static let privateFeeds: [(name: String, feed: String, enclosure: String, presence: FeedCredentialPresence,
                                       byEnclosure: Bool)] = [
        ("a paid-feed host", "https://www.patreon.com/rss/someshow", enclosure, .absent, false),
        ("an enclosure on a paid-feed host", "https://f/show.xml", "https://media.supercast.com/ep.mp3", .absent, true),
        ("a stored credential", "https://f/show.xml", enclosure, .present, false),
        ("the Keychain could not answer", "https://f/show.xml", enclosure, .unknown, false),
        ("a membership word in the feed path", "https://f/premium/show.xml", enclosure, .absent, false),
        ("a user name in the enclosure", "https://f/show.xml", "https://u:p@cdn/ep.mp3", .absent, true),
    ]

    /// The share menu's three items.
    private enum ShareKindCase: CaseIterable { case episode, position, podcast }

    private func shareRequest(_ kind: ShareKindCase, feed: String, enclosure: String, link: String?) -> ShareRequest {
        switch kind {
        case .episode:
            ShareRequest(kind: .episode, podcastUrl: feed, episodeUrl: enclosure, episodeGuid: "g1", startSec: nil,
                         episodeTitle: "Ep 1", podcastTitle: "Show", episodeLink: link)
        case .position:
            ShareRequest(kind: .episode, podcastUrl: feed, episodeUrl: enclosure, episodeGuid: "g1", startSec: 61,
                         episodeTitle: "Ep 1", podcastTitle: "Show", episodeLink: link)
        case .podcast:
            ShareRequest(kind: .podcast, podcastUrl: feed, episodeUrl: nil, episodeGuid: nil, startSec: nil,
                         episodeTitle: nil, podcastTitle: "Show", episodeLink: link)
        }
    }

    /// The words each kind of plain share puts before its link.
    private func plainText(_ kind: ShareKindCase) -> String? {
        switch kind {
        case .episode: ShareService.shareEpisode(title: "Ep 1", podcastTitle: "Show", link: nil).first as? String
        case .position: ShareService.sharePosition(episodeTitle: "Ep 1", podcastTitle: "Show", position: 61, link: nil).first as? String
        case .podcast: ShareService.sharePodcast(title: "Show", website: nil, feedUrl: nil).first as? String
        }
    }

    /// A builder whose share server would mint a link for anything, so a request that reaches it shows in the counts.
    private func mintingBuilder(presence: FeedCredentialPresence, client: FakeShareClient) -> ShareLinkBuilder {
        ShareLinkBuilder(tokenProvider: FakeAppCheckTokenProvider(result: .success("tok")), client: client,
                         authProvider: FakeAuthProvider(token: "jwt"), feedCredentialPresence: { _ in presence })
    }

    /// `page` nil: the share is refused. Otherwise exactly the kind's plain words and that page.
    private func assertShares(_ outcome: ShareOutcome, onlyPage page: String?, kind: ShareKindCase, _ name: String,
                              file: StaticString = #filePath, line: UInt = #line) {
        guard let page else {
            XCTAssertTrue(outcome.isRefusal, "\(name): expected a refusal, got \(outcome)", file: file, line: line)
            return
        }
        guard case .items(let items) = outcome else {
            XCTFail("\(name): refused, expected the page", file: file, line: line); return
        }
        XCTAssertEqual(items.count, 2, "\(name): \(items)", file: file, line: line)
        XCTAssertEqual(items.first as? String, plainText(kind), name, file: file, line: line)
        XCTAssertEqual((items.last as? URL)?.absoluteString, page, name, file: file, line: line)
    }

    func test_privateOrPaidFeed_withAPublicPage_sharesTheTitleAndThatPageAlone() async {
        for feed in Self.privateFeeds {
            for kind in ShareKindCase.allCases where !(feed.byEnclosure && kind == .podcast) {
                let client = FakeShareClient(result: .success(Self.shareURL))
                let outcome = await mintingBuilder(presence: feed.presence, client: client)
                    .makeItems(for: shareRequest(kind, feed: feed.feed, enclosure: feed.enclosure, link: Self.publicPage))
                assertShares(outcome, onlyPage: Self.publicPage, kind: kind, "\(feed.name), \(kind)")
                XCTAssertEqual(client.createCallCount + client.authenticatedCallCount, 0, "\(feed.name), \(kind): reached the share server")
            }
        }
    }

    /// A private or paid feed's page is shared only when it passes both tests: the server's own rule (as the web's share
    /// menu judges it, `episodeLink && !isPrivateFeed(episodeLink)`) and the stricter `FeedURLPrivacy` test the system
    /// surfaces use (no query at all, no membership word, no token-shaped path). It must also be a web address and not the
    /// feed's or the enclosure's own address. Anything else is refused: a page from a private feed is suspect.
    func test_privateOrPaidFeed_sharesItsPageOnlyWhenBothPrivacyTestsCallItPublic() async {
        let feed = "https://f/show.xml"   // private by its stored credential, so only the page decides
        let pages: [(name: String, link: String?, shared: Bool, episodeOnly: Bool)] = [
            ("a plain page", Self.publicPage, true, false),
            ("a query, which the server rule allows but FeedURLPrivacy does not", "https://show.example/ep1?id=1", false, false),
            ("campaign parameters", "https://show.example/ep1?utm_source=rss&utm_medium=podcast", false, false),
            ("a membership word in the path", "https://show.example/members/ep1", false, false),
            ("a token-shaped path segment", "https://show.example/ep/9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08", false, false),
            ("a UUID path segment", "https://show.example/ep/123e4567-e89b-12d3-a456-426614174000", false, false),
            ("no page", nil, false, false),
            ("an empty page", "", false, false),
            ("not a web address", "javascript:alert(1)", false, false),
            ("a credential parameter", "https://show.example/ep1?token=t", false, false),
            ("an escaped credential name after a ';'", "https://show.example/ep1?a=1;%73ig=x", false, false),
            ("credentials before the host", "https://u:p@show.example/ep1", false, false),
            ("a page on a paid-feed host", "https://www.patreon.com/posts/ep1", false, false),
            ("Substack's private path", "https://api.substack.com/p/private/ep1", false, false),
            ("the feed's own address", feed, false, false),
            ("the feed's own address, spelled another way", "HTTPS://F/show.xml/", false, false),
            ("the enclosure's own address", Self.enclosure, false, true),
        ]
        for page in pages {
            for kind in ShareKindCase.allCases where !(page.episodeOnly && kind == .podcast) {
                let client = FakeShareClient(result: .success(Self.shareURL))
                let outcome = await mintingBuilder(presence: .present, client: client)
                    .makeItems(for: shareRequest(kind, feed: feed, enclosure: Self.enclosure, link: page.link))
                assertShares(outcome, onlyPage: page.shared ? page.link : nil, kind: kind, "\(page.name), \(kind)")
                XCTAssertEqual(client.createCallCount + client.authenticatedCallCount, 0, "\(page.name), \(kind)")
            }
        }
        for kind in ShareKindCase.allCases {
            let outcome = await mintingBuilder(presence: .absent, client: FakeShareClient(result: .success(Self.shareURL)))
                .makeItems(for: shareRequest(kind, feed: "https://www.patreon.com/rss/someshow", enclosure: Self.enclosure, link: nil))
            assertShares(outcome, onlyPage: nil, kind: kind, "paid-feed host with no page, \(kind)")
        }
    }

    /// Whatever else fails (offline, the daily cap, an older server, App Check), a private or paid feed's share carries
    /// neither its feed nor its enclosure: its public page, or a refusal. Nothing is sent, so nothing can fail on the way.
    @MainActor
    func test_anyFailure_neverSharesAPrivateFeedsAddressOrEnclosure() async {
        let failures: [(name: String, token: Result<String, Error>, create: Result<URL, Error>)] = [
            ("offline", .success("tok"), .failure(URLError(.notConnectedToInternet))),
            ("the daily cap", .success("tok"), .failure(ShareClientError.rejected(429))),
            ("an older server", .success("tok"), .failure(ShareClientError.rejected(404))),
            ("an unreadable answer", .success("tok"), .failure(ShareClientError.badResponse)),
            ("App Check unavailable", .failure(AppCheckTokenError.unavailable), .success(Self.shareURL)),
            ("App Check not allowed", .success("tok"), .failure(ShareClientError.appNotAllowed)),
        ]
        for feed in Self.privateFeeds {
            for failure in failures {
                let builder = ShareLinkBuilder(tokenProvider: FakeAppCheckTokenProvider(result: failure.token),
                                               client: FakeShareClient(result: failure.create),
                                               feedCredentialPresence: { _ in feed.presence })
                for kind in ShareKindCase.allCases where !(feed.byEnclosure && kind == .podcast) {
                    for page in [nil, Self.publicPage] {
                        let outcome = await builder.makeItems(
                            for: shareRequest(kind, feed: feed.feed, enclosure: feed.enclosure, link: page))
                        assertShares(outcome, onlyPage: page, kind: kind, "\(feed.name), \(failure.name), \(kind), page \(page ?? "none")")
                    }
                }
                let note = Annotation(episodeUrl: feed.enclosure, podcastUrl: feed.feed, episodeGuid: "g1", timestampSec: 42,
                                      noteText: "n", podcastTitle: "Show", episodeTitle: "Ep 1")
                let noteOutcome = await builder.makeNoteItems(for: NoteShareRequest(annotation: note))
                XCTAssertTrue(noteOutcome.isRefusal, "\(feed.name), \(failure.name): note \(noteOutcome)")
            }
        }
    }

    /// A public feed shares exactly as before: the episode's page, the show's website or else its feed. Only a private
    /// feed's page is judged, so a public feed's page keeps its query.
    func test_publicFeed_plainFallback_isUnchanged() async throws {
        let feed = "https://f/show.xml"
        let pageWithQuery = "https://show.example/ep1?ref=rss"
        let cases: [(kind: ShareKindCase, link: String?, expectedURL: String?)] = [
            (.episode, pageWithQuery, pageWithQuery),
            (.position, Self.publicPage, Self.publicPage),
            (.episode, nil, nil),
            (.podcast, Self.publicPage, Self.publicPage),
            (.podcast, nil, feed),
        ]
        for c in cases {
            let builder = ShareLinkBuilder(tokenProvider: FakeAppCheckTokenProvider(result: .failure(AppCheckTokenError.unavailable)),
                                           client: FakeShareClient(result: .failure(ShareClientError.badResponse)),
                                           feedCredentialPresence: { _ in .absent })
            let items = try await builder.makeItems(for: shareRequest(c.kind, feed: feed, enclosure: Self.enclosure, link: c.link))
                .sharedItems
            XCTAssertEqual(items.first as? String, plainText(c.kind), "\(c.kind)")
            XCTAssertEqual(items.compactMap { ($0 as? URL)?.absoluteString }, c.expectedURL.map { [$0] } ?? [], "\(c.kind)")
        }
    }

    /// A clip or topic share of a private or paid feed (by iOS's gate, or by the server refusing the Bearer call) falls back
    /// to its public page, or is refused; never a page that is private itself.
    func test_clipShare_privateOrPaidFeed_sharesThePublicPage_orIsRefused() async throws {
        let at100 = "🎧 I'm at \(PlayerManager.formatTimestamp(100)) in Ep 1 — Show"
        let feeds: [(name: String, podcastUrl: String, bearer: Result<URL, Error>, bearerCalls: Int)] = [
            ("a paid-feed host", "https://www.patreon.com/rss/someshow", .success(Self.shareURL), 0),
            ("the server's private_feed refusal", "https://f/show.xml", .failure(ShareClientError.privateFeed), 1),
        ]
        let pages: [(link: String?, shared: String?)] = [
            (Self.publicPage, Self.publicPage), (nil, nil), ("https://show.example/ep1?token=t", nil),
        ]
        for feed in feeds {
            for page in pages {
                let name = "\(feed.name), page \(page.link ?? "none")"
                let client = FakeShareClient(result: .success(Self.shareURL), authenticatedResult: feed.bearer)
                let builder = ShareLinkBuilder(tokenProvider: FakeAppCheckTokenProvider(result: .success("tok")), client: client,
                                               authProvider: FakeAuthProvider(token: "jwt"), feedCredentialPresence: { _ in .absent })
                let outcome = await builder.makeClipItems(
                    for: ClipShareRequest(run: try topicRun(), source: source(podcastUrl: feed.podcastUrl), episodeLink: page.link))
                if let shared = page.shared {
                    guard case .items(let items) = outcome else { XCTFail("\(name): refused"); continue }
                    XCTAssertEqual(items.first as? String, at100, name)
                    XCTAssertEqual(items.compactMap { ($0 as? URL)?.absoluteString }, [shared], name)
                } else {
                    XCTAssertTrue(outcome.isRefusal, "\(name): \(outcome)")
                }
                XCTAssertEqual(client.authenticatedCallCount, feed.bearerCalls, name)
                XCTAssertEqual(client.createCallCount, 0, name)
            }
        }
    }

    // MARK: - A public feed's enclosure that the server rule calls private

    /// A public feed whose enclosure the server's rule calls private (a credential parameter, credentials before the host,
    /// Substack's private path) is still a public feed: the share is not refused, but the enclosure goes nowhere, neither to
    /// the share server nor into the note's fallback, whatever stopped the rich link. Harmless parameters change nothing.
    @MainActor
    func test_publicFeed_enclosureTheServerRuleCallsPrivate_isDropped_andAHarmlessOneIsKept() async throws {
        let text = ShareService.noteShareText(noteText: "n", transcriptText: nil, episodeTitle: "Ep 1", podcastTitle: "Show")
        let cases: [(name: String, enclosure: String, failure: Error, kept: Bool)] = [
            ("?token=, offline", "https://cdn/ep.mp3?token=abc", URLError(.notConnectedToInternet), false),
            ("?token=, at the daily cap", "https://cdn/ep.mp3?token=abc", ShareClientError.rejected(429), false),
            ("an escaped credential name after a ';'", "https://cdn/ep.mp3?a=1;%73ig=x", URLError(.notConnectedToInternet), false),
            ("Substack's private path", "https://api.substack.com/feed/podcast/1/private/ep.mp3", ShareClientError.rejected(429), false),
            ("harmless parameters, offline", "https://cdn/ep.mp3?awCollectionId=1&awEpisodeId=2", URLError(.notConnectedToInternet), true),
            ("campaign parameters, at the daily cap", "https://cdn/ep.mp3?utm_source=rss&utm_medium=podcast", ShareClientError.rejected(429), true),
        ]
        for c in cases {
            let client = FakeShareClient(result: .failure(c.failure))
            let builder = ShareLinkBuilder(tokenProvider: FakeAppCheckTokenProvider(result: .success("tok")), client: client,
                                           feedCredentialPresence: { _ in .absent })
            let note = Annotation(episodeUrl: c.enclosure, podcastUrl: "https://f/show.xml", episodeGuid: "g1", timestampSec: 42,
                                  noteText: "n", podcastTitle: "Show", episodeTitle: "Ep 1")
            let outcome = await builder.makeNoteItems(for: NoteShareRequest(annotation: note))
            guard case .items(let items) = outcome else { XCTFail("\(c.name): a public feed's note share was refused"); continue }
            XCTAssertEqual(items.first as? String, text, c.name)
            XCTAssertEqual(items.compactMap { ($0 as? URL)?.absoluteString }, c.kept ? [c.enclosure] : [], c.name)
            XCTAssertEqual(client.createCallCount, c.kept ? 1 : 0, "\(c.name): the share server saw the enclosure")
        }
        // The episode, position and clip shares never send such an enclosure either; they fall back to the page.
        let secret = "https://cdn/ep.mp3?token=abc"
        for kind in [ShareKindCase.episode, .position] {
            let client = FakeShareClient(result: .success(Self.shareURL))
            let outcome = await mintingBuilder(presence: .absent, client: client)
                .makeItems(for: shareRequest(kind, feed: "https://f/show.xml", enclosure: secret, link: Self.publicPage))
            assertShares(outcome, onlyPage: Self.publicPage, kind: kind, "\(kind) with a secret enclosure")
            XCTAssertEqual(client.createCallCount + client.authenticatedCallCount, 0, "\(kind): the share server saw the enclosure")
        }
        let client = FakeShareClient(result: .success(Self.shareURL))
        let clip = await mintingBuilder(presence: .absent, client: client).makeClipItems(
            for: ClipShareRequest(run: try topicRun(), source: source(audioUrl: secret), episodeLink: Self.publicPage))
        XCTAssertEqual(try clip.sharedItems.compactMap { ($0 as? URL)?.absoluteString }, [Self.publicPage], "clip")
        XCTAssertEqual(client.createCallCount + client.authenticatedCallCount, 0, "clip: the share server saw the enclosure")
    }

    /// Every address of `private-feed-cases.json` as a public feed's enclosure, in a note share that cannot mint a link
    /// (offline, the daily cap): one the server's rule calls private never reaches the share server or the share sheet; the
    /// share is refused only where the share gate calls the whole share private (credentials or a paid-feed host), and is
    /// otherwise the text alone. One the rule calls public is shared as before.
    @MainActor
    func test_noteShare_publicFeed_everyFixtureEnclosure_followsTheServerRule() async throws {
        let fixture = try ServerFixtures.object("private-feed-cases")
        let cases = try XCTUnwrap(fixture["cases"] as? [[String: Any]], "private-feed-cases.json has no `cases`")
        XCTAssertGreaterThanOrEqual(cases.count, 118, "the fixture has been emptied")
        let feed = "https://f/show.xml"
        let text = ShareService.noteShareText(noteText: "n", transcriptText: nil, episodeTitle: "Ep 1", podcastTitle: "Show")
        let failures: [(name: String, error: Error)] = [("offline", URLError(.notConnectedToInternet)),
                                                        ("the daily cap", ShareClientError.rejected(429))]
        for row in cases {
            let address = try XCTUnwrap(row["url"] as? String)
            let isPrivate = try XCTUnwrap(row["private"] as? Bool)
            for failure in failures {
                let name = "\(address.debugDescription), \(failure.name)"
                let client = FakeShareClient(result: .failure(failure.error))
                let builder = ShareLinkBuilder(tokenProvider: FakeAppCheckTokenProvider(result: .success("tok")), client: client,
                                               feedCredentialPresence: { _ in .absent })
                let note = Annotation(episodeUrl: address, podcastUrl: feed, episodeGuid: "g1", timestampSec: 42,
                                      noteText: "n", podcastTitle: "Show", episodeTitle: "Ep 1")
                let outcome = await builder.makeNoteItems(for: NoteShareRequest(annotation: note))
                if isPrivate {
                    XCTAssertEqual(client.createCallCount, 0, "\(name): a private enclosure reached the share server")
                    if builder.isPrivateFeed(podcastUrl: feed, episodeUrl: address) {
                        XCTAssertTrue(outcome.isRefusal, "\(name): \(outcome)")
                    } else {
                        guard case .items(let items) = outcome else { XCTFail("\(name): refused"); continue }
                        XCTAssertEqual(items.count, 1, "\(name): \(items)")
                        XCTAssertEqual(items.first as? String, text, name)
                    }
                } else {
                    XCTAssertEqual(client.createCallCount, 1, "\(name): a public enclosure still tries for a rich link")
                    guard case .items(let items) = outcome else { XCTFail("\(name): refused"); continue }
                    XCTAssertEqual(items.first as? String, text, name)
                    XCTAssertEqual(items.dropFirst().compactMap { ($0 as? URL)?.absoluteString },
                                   URL(string: address).map { [$0.absoluteString] } ?? [], name)
                }
            }
        }
    }

    // MARK: - Note share

    private static let noteEpisodeUrl = "https://cdn/ep.mp3"

    private func note(at seconds: Double = 342.57, quote: String? = "the quoted line") -> Annotation {
        Annotation(episodeUrl: Self.noteEpisodeUrl, podcastUrl: "https://f/show.xml", episodeGuid: "g1",
                   timestampSec: seconds, noteText: "A private thought", transcriptText: quote,
                   podcastTitle: "Show", episodeTitle: "Ep 1")
    }

    private var noteText: String {
        ShareService.noteShareText(noteText: "A private thought", transcriptText: "the quoted line",
                                   episodeTitle: "Ep 1", podcastTitle: "Show")
    }

    /// `NoteShareRequest.wholeSeconds`: the route answers 400 to a fraction (the server reads whole seconds), and a
    /// non-finite or huge value must never trap an `Int` conversion.
    func test_wholeSeconds_floors_andNeverTraps() {
        let table: [(Double, Int)] = [(12.9, 12), (342.57, 342), (0, 0), (-1, 0), (-0.5, 0), (.nan, 0),
                                      (.infinity, 0), (-.infinity, 0), (1e300, 0), (9.3e18, 0), (7_200, 7_200)]
        for (input, expected) in table {
            XCTAssertEqual(NoteShareRequest.wholeSeconds(input), expected, "\(input)")
        }
    }

    @MainActor
    func test_makeNoteItems_mintsAnEpisodeShareAtTheNotesWholeSecond() async throws {
        let client = FakeShareClient(result: .success(Self.shareURL))
        let builder = ShareLinkBuilder(tokenProvider: FakeAppCheckTokenProvider(result: .success("tok")), client: client)
        let request = NoteShareRequest(annotation: note())
        let items = try await builder.makeNoteItems(for: request).sharedItems

        let payload = try XCTUnwrap(client.createPayloads.first)
        XCTAssertEqual(client.createCallCount, 1)
        XCTAssertEqual(payload.kind, .episode)
        XCTAssertEqual(payload.startSec, 342, "whole seconds: a fraction is a 400")
        XCTAssertEqual(payload.podcastUrl, "https://f/show.xml")
        XCTAssertEqual(payload.episodeUrl, Self.noteEpisodeUrl)
        XCTAssertEqual(payload.episodeGuid, "g1")
        XCTAssertNil(payload.clipId)
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(items.first as? String, noteText)
        XCTAssertEqual(items.last as? URL, Self.shareURL)

        // The note leaves the device only in the share sheet: the request body the real client would send holds none of it.
        let body = try XCTUnwrap(ShareClient.makeCreateRequest(token: "tok", payload: payload).httpBody)
        let sent = String(decoding: body, as: UTF8.self)
        XCTAssertFalse(sent.contains("A private thought"))
        XCTAssertFalse(sent.contains("the quoted line"))
    }

    @MainActor
    func test_makeNoteItems_signedIn_usesTheBearerPath() async throws {
        let client = FakeShareClient(result: .failure(ShareClientError.badResponse), authenticatedResult: .success(Self.shareURL))
        let builder = ShareLinkBuilder(tokenProvider: FakeAppCheckTokenProvider(result: .success("tok")),
                                       client: client, authProvider: FakeAuthProvider(token: "jwt"))
        let items = try await builder.makeNoteItems(for: NoteShareRequest(annotation: note())).sharedItems
        XCTAssertEqual(client.authenticatedCallCount, 1)
        XCTAssertEqual(client.createCallCount, 0, "a signed-in share never spends the App Check allowance")
        XCTAssertEqual(try XCTUnwrap(client.authenticatedPayloads.first).startSec, 342)
        XCTAssertEqual(try XCTUnwrap(client.authenticatedPayloads.first).kind, .episode)
        XCTAssertNil(client.authenticatedPayloads.first?.clipId)
        XCTAssertEqual(items.count, 2, "the text and the link")
        XCTAssertEqual(items.first as? String, noteText, "the same text as the App Check path")
        XCTAssertEqual(items.last as? URL, Self.shareURL)
    }

    @MainActor
    func test_makeNoteItems_fallsBackToTheEpisodeAudioLink() async throws {
        let client = FakeShareClient(result: .failure(ShareClientError.badResponse))
        let builder = ShareLinkBuilder(tokenProvider: FakeAppCheckTokenProvider(result: .success("tok")), client: client)
        let items = try await builder.makeNoteItems(for: NoteShareRequest(annotation: note())).sharedItems
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(items.first as? String, noteText, "the text is the same with or without a rich link")
        XCTAssertEqual((items.last as? URL)?.absoluteString, Self.noteEpisodeUrl)
    }

    @MainActor
    func test_makeNoteItems_noRichLinkAndNoEpisodeUrl_isTheTextAlone() async throws {
        let bare = Annotation(episodeUrl: "", podcastUrl: "https://f/show.xml", timestampSec: 5, noteText: "A private thought")
        let client = FakeShareClient(result: .failure(ShareClientError.badResponse))
        let builder = ShareLinkBuilder(tokenProvider: FakeAppCheckTokenProvider(result: .success("tok")), client: client)
        let items = try await builder.makeNoteItems(for: NoteShareRequest(annotation: bare)).sharedItems
        XCTAssertEqual(items.count, 1, "an empty address is not a link")
        XCTAssertEqual(items.first as? String,
                       ShareService.noteShareText(noteText: "A private thought", transcriptText: nil, episodeTitle: "", podcastTitle: ""))
    }

    // MARK: - The Notes row

    /// Thrown when the scan cannot read its target: a thrown error fails the test, where a skip would report as a pass.
    private struct NoteRowScanFailure: Error, CustomStringConvertible {
        let description: String
    }

    /// The body of `NotesView.noteRow`, by brace matching from the function's opening brace. Comments are blanked and strings
    /// kept (the assertions read the words), and the braces are matched on the text with its strings blanked as well, so a brace
    /// inside a string cannot unbalance the walk.
    private func noteRowBody() throws -> String {
        var root = URL(fileURLWithPath: #filePath)
        root.deleteLastPathComponent()
        root.deleteLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/Views/NotesView.swift"), encoding: .utf8)
        let structure = SourceScanning.masked(source)
        let readable = SourceScanning.masked(source, keepStrings: true)
        guard let start = SourceScanning.indices(of: "func noteRow(", in: structure).first else {
            throw NoteRowScanFailure(description: "noteRow is gone: the scan is looking at the wrong function")
        }
        guard let open = structure[start...].firstIndex(of: "{") else {
            throw NoteRowScanFailure(description: "noteRow has no opening brace")
        }
        guard let close = SourceScanning.matching(structure, open: open) else {
            throw NoteRowScanFailure(description: "braces do not balance after noteRow")
        }
        return String(readable[open...close])
    }

    func test_notesRow_offersShareNote() throws {
        let body = try noteRowBody().filter { !$0.isWhitespace }
        XCTAssertGreaterThan(body.count, 200, "the extracted body is too small to be noteRow")
        XCTAssertTrue(body.contains(".contextMenu{Button{share(annotation)}label:{Label(\"ShareNote\",systemImage:\"square.and.arrow.up\")}"),
                      "the row needs a context menu with Share Note")
        XCTAssertTrue(body.contains(".accessibilityAction(named:Text(\"ShareNote\")){share(annotation)}"),
                      "VoiceOver needs a Share Note action")
        XCTAssertTrue(body.contains("editingAnnotation=annotation"), "tap-to-edit stays")
        XCTAssertTrue(body.contains(".accessibilityValue(NotesRowAccessibility.value("), "the row's value stays")
    }

    // MARK: - The server's private-feed rule (private-feed-cases.json)

    /// The fixture's paid-feed host rows: the server rule's rule 2 (`ultra.IsPrivateFeed`), which the share gate ports as
    /// `PaidFeedHost`. Before the port these were the server-private feeds iOS still sent.
    private static let paidHostCases: Set<String> = [
        "https://patreon.com/rss/someshow",
        "https://www.patreon.com/rss/someshow",
        "https://WWW.Patreon.COM/rss/someshow",
        "https://www.patreon.com:8443/rss/x",
        "https://www.patreon.com:/rss/x",
        "https://www.patreon.com./rss/x",
        "https://show.supercast.com/feeds/abc",
        "https://show.supercast.com.:443/feeds/x",
        "https://feeds.supercast.tech/x.rss",
        "https://slate.supportingcast.fm/content/abc.rss",
        "https://acme.memberful.com/rss/123",
        "https://access.acast.com/rss/abc/def",
        "https://subscribers.transistor.fm/abc",
    ]

    /// The share gate matches the server's rule: every address the rule calls private is private to the share gate as the
    /// feed, and the paid-host rule calls exactly the fixture's paid-host rows private, as the feed or the enclosure, and
    /// nothing else. iOS calling a server-public feed private is allowed (its rule is stricter on any query and on
    /// token-shaped paths), so a server-public row is checked where only the paid-host rule judges it: as the enclosure
    /// beside a public feed. The fixture is vendored from the server.
    func test_shareGate_matchesTheServersPrivateFeedRule() throws {
        let fixture = try ServerFixtures.object("private-feed-cases")
        let cases = try XCTUnwrap(fixture["cases"] as? [[String: Any]], "private-feed-cases.json has no `cases`")
        let rows = try cases.map { row -> (url: String, isPrivate: Bool) in
            let url = try XCTUnwrap(row["url"] as? String, "a case has no `url`")
            return (url, try XCTUnwrap(row["private"] as? Bool, "\(url) has no `private`"))
        }
        let serverPrivate = rows.filter(\.isPrivate).map(\.url)
        let serverPublic = rows.filter { !$0.isPrivate }.map(\.url)
        // A fixture that lost its rows would pass every assertion below.
        XCTAssertGreaterThanOrEqual(rows.count, 118, "the fixture has 118 cases; it has been emptied")
        XCTAssertGreaterThanOrEqual(serverPrivate.count, 64, "the fixture has 64 private cases; it has been emptied")
        XCTAssertTrue(Self.paidHostCases.isSubset(of: Set(serverPrivate)), "a named paid-host row is not a private row of the fixture")

        let builder = ShareLinkBuilder(tokenProvider: FakeAppCheckTokenProvider(result: .success("tok")),
                                       client: FakeShareClient(result: .success(Self.shareURL)),
                                       feedCredentialPresence: { _ in .absent })
        let publicFeed = "https://f/show.xml"
        XCTAssertEqual(serverPrivate.filter { !builder.isPrivateFeed(podcastUrl: $0, episodeUrl: nil) }, [],
                       "server-private feeds the share gate would send to the server")
        XCTAssertEqual(Set(rows.map(\.url).filter(PaidFeedHost.matches)), Self.paidHostCases,
                       "the paid-host rule matches exactly the fixture's paid-host rows")
        XCTAssertEqual(rows.filter { ServerPrivateFeedRule.matches($0.url) != $0.isPrivate }.map(\.url), [],
                       "the port of the server's whole rule disagrees with the fixture")
        XCTAssertEqual(Self.paidHostCases.filter { !builder.isPrivateFeed(podcastUrl: publicFeed, episodeUrl: $0) }.sorted(), [],
                       "an enclosure on a paid-feed host is private too")
        XCTAssertEqual(serverPublic.filter { builder.isPrivateFeed(podcastUrl: publicFeed, episodeUrl: $0) }, [],
                       "server-public addresses the paid-host rule made private")
        let nearMisses = ["https://notpatreon.com/feed", "https://patreon.com.example.net/feed", "https://acast.com/public/shows/abc",
                          "https://feeds.acast.com/public/shows/abc", "https://feeds.transistor.fm/show"]
        XCTAssertEqual(nearMisses.filter { builder.isPrivateFeed(podcastUrl: $0, episodeUrl: nil) }, [],
                       "a host that only looks like a paid one stays public")
    }
}

extension ShareOutcome {
    /// The share sheet's items. A refusal throws, so a test that expects items fails on it.
    var sharedItems: [Any] {
        get throws {
            guard case .items(let items) = self else { throw ShareRefusedInTest() }
            return items
        }
    }

    var isRefusal: Bool {
        if case .refusedPrivateFeed = self { return true }
        return false
    }
}

struct ShareRefusedInTest: Error, CustomStringConvertible {
    var description: String { "the share was refused as a private or paid feed" }
}

final class FakeShareClient: ShareCreating, @unchecked Sendable {
    let result: Result<URL, Error>
    var authenticatedResult: Result<URL, Error>?
    private(set) var createCallCount = 0
    private(set) var authenticatedCallCount = 0
    private(set) var authenticatedPayloads: [ShareCreatePayload] = []
    private(set) var createPayloads: [ShareCreatePayload] = []
    init(result: Result<URL, Error>, authenticatedResult: Result<URL, Error>? = nil) {
        self.result = result
        self.authenticatedResult = authenticatedResult
    }
    func createShare(_ payload: ShareCreatePayload, token: String) async throws -> URL {
        createCallCount += 1
        createPayloads.append(payload)
        return try result.get()
    }
    func createShareAuthenticated(_ payload: ShareCreatePayload, bearerToken: String) async throws -> URL {
        authenticatedCallCount += 1
        authenticatedPayloads.append(payload)
        return try (authenticatedResult ?? result).get()
    }
    /// The Enhanced share's answer; nil throws `badResponse`, as a client that cannot make one would.
    var enhancedResult: Result<ShareCreateAnswer, Error>?
    private(set) var enhancedPayloads: [ShareCreatePayload] = []
    private(set) var enhancedTokens: [String] = []
    func createEnhancedShare(_ payload: ShareCreatePayload, bearerToken: String) async throws -> ShareCreateAnswer {
        enhancedPayloads.append(payload)
        enhancedTokens.append(bearerToken)
        return try (enhancedResult ?? .failure(ShareClientError.badResponse)).get()
    }
}

/// Minimal AuthProvider fake for share tests.
struct FakeAuthProvider: AuthProvider, @unchecked Sendable {
    let token: String?
    func signIn(email: String, password: String) async throws -> String { "" }
    func createUser(email: String, password: String) async throws -> String { "" }
    func getValidToken() async throws -> String {
        guard let token else { throw AuthProviderError.notAuthenticated }
        return token
    }
    func signOut() async {}
    var isAuthenticated: Bool { token != nil }
    var currentUserEmail: String? { nil }
}

#if os(iOS)
import UIKit

/// The refusal reaches the listener: `SharePresenter` shows an alert, never a share sheet and never nothing. Hosted in a
/// window of the test host's own scene, because only an attached window can present.
@MainActor
final class ShareRefusalAlertTests: XCTestCase {
    func test_aRefusedShare_showsTheAlert_withItsTitleMessageAndOneButton() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first,
                                  "the test host has no window scene")
        let window = UIWindow(windowScene: scene)
        let root = UIViewController()
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer {
            root.presentedViewController?.dismiss(animated: false)
            window.isHidden = true
        }
        let anchor = SharePresentationAnchor()
        anchor.viewController = root

        SharePresenter.present(.refusedPrivateFeed, from: anchor)

        // The presenter waits out a menu's dismissal first; poll the run loop that serves it, no sleep.
        let deadline = Date().addingTimeInterval(5)
        while !(root.presentedViewController is UIAlertController), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        let alert = try XCTUnwrap(root.presentedViewController as? UIAlertController, "no alert was presented")
        XCTAssertEqual(alert.preferredStyle, .alert)
        XCTAssertEqual(alert.title, ShareRefusalCopy.title)
        XCTAssertEqual(alert.message, ShareRefusalCopy.message)
        XCTAssertEqual(alert.actions.map(\.title), [String(localized: "OK")])
    }
}
#endif
