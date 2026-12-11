import XCTest
import AVFoundation
@testable import YourPods

/// A password-protected feed's login goes with an episode's audio only to the feed's own host, or to an audio host
/// that asks for it by answering 401 to one unauthenticated probe.
///
/// Every network edge of `playEpisode` is stubbed: the probe through `loginProbe`, redirect resolution through the
/// injected resolver, and the player asset through `assetFactory`, the one place the headers that reach AVFoundation
/// can be read (`AVURLAsset` has no getter for its options). The asset the stub factory hands the player is a file
/// path that cannot exist, so the player never opens a connection to the addresses under test.
final class StreamLoginHostScopeTests: XCTestCase {

    private static let feed = "https://pod.example.com/feed.xml"
    private static let login = ["Authorization": "Basic dTpw"]
    private static let feedHostAudio = "https://pod.example.com/a.mp3"
    private static let otherHostAudio = "https://media.example.net/a.mp3"
    private static let cdnAudio = "https://cdn.example.net/a.mp3"
    private static let openAudio = "https://s3.example.org/a.mp3"
    /// Tracking prefixes P3 strips (`TrackingURLStripper`): to the feed's own host, and to another host.
    private static let trackedFeedHostAudio = "https://dts.podtrac.com/redirect.mp3/pod.example.com/a.mp3"
    private static let trackedOtherHostAudio = "https://dts.podtrac.com/redirect.mp3/media.example.net/a.mp3"
    private static let inertAsset = URL(filePath: "/dev/null/stream-login-host-scope.mp3")

    private struct Row {
        let name: String
        let audioUrl: String
        var podcastUrl = StreamLoginHostScopeTests.feed
        var hasLogin = true
        /// True: the item arrives with no login, as a restored or sync-rebuilt one does, and the login comes from the
        /// live lookup (`authHeaderResolver`, the Keychain in production) for the feed's URL.
        var loginFromKeychain = false
        /// P3 on for the item. `contacted` is then what `TrackingURLStripper` makes of `audioUrl`.
        var privacyMode = false
        /// The address playback actually contacts, which the route, the probe and the resolver see; nil: `audioUrl`.
        var contacted: String? = nil
        var online = true
        /// What the probe answers if it runs. Rows that expect no probe still inject one, so a stray call is counted
        /// rather than sent.
        var probeAnswer: StreamLoginPolicy.ProbeResult = .unknown
        /// What the resolver returns for the contacted address; nil echoes it.
        var resolvesTo: String? = nil
        let assetUrl: String
        let assetHasLogin: Bool
        let probeCalls: Int
        /// nil: the resolver must not run. Otherwise it runs once for the contacted address, with the login or
        /// without it.
        let resolverGetsLogin: Bool?
    }

    /// Rows 1, 2 and 8 are what playback has always done for audio on the feed's host. Row 10 of the design table is
    /// row 3 plus "`currentItem` keeps the login", which every row here asserts.
    private static let rows: [Row] = [
        Row(name: "1 feed host", audioUrl: feedHostAudio,
            assetUrl: feedHostAudio, assetHasLogin: true, probeCalls: 0, resolverGetsLogin: true),
        Row(name: "2 feed host, redirected to a CDN", audioUrl: feedHostAudio, resolvesTo: cdnAudio,
            assetUrl: cdnAudio, assetHasLogin: false, probeCalls: 0, resolverGetsLogin: true),
        Row(name: "3+10 other host, open", audioUrl: otherHostAudio, probeAnswer: .open(openAudio),
            assetUrl: openAudio, assetHasLogin: false, probeCalls: 1, resolverGetsLogin: nil),
        Row(name: "4 other host asks", audioUrl: otherHostAudio, probeAnswer: .wantsLogin,
            assetUrl: otherHostAudio, assetHasLogin: true, probeCalls: 1, resolverGetsLogin: true),
        Row(name: "5 other host asks, redirected to a CDN", audioUrl: otherHostAudio, probeAnswer: .wantsLogin,
            resolvesTo: cdnAudio,
            assetUrl: cdnAudio, assetHasLogin: false, probeCalls: 1, resolverGetsLogin: true),
        Row(name: "6 other host, probe unknown", audioUrl: otherHostAudio, probeAnswer: .unknown,
            assetUrl: otherHostAudio, assetHasLogin: false, probeCalls: 1, resolverGetsLogin: false),
        Row(name: "7 other host, offline", audioUrl: otherHostAudio, online: false,
            assetUrl: otherHostAudio, assetHasLogin: false, probeCalls: 0, resolverGetsLogin: nil),
        Row(name: "8 feed host, offline", audioUrl: feedHostAudio, online: false,
            assetUrl: feedHostAudio, assetHasLogin: true, probeCalls: 0, resolverGetsLogin: nil),
        Row(name: "9 other host, no login anywhere", audioUrl: otherHostAudio, hasLogin: false,
            assetUrl: otherHostAudio, assetHasLogin: false, probeCalls: 0, resolverGetsLogin: false),
        Row(name: "11 feed URL missing", audioUrl: feedHostAudio, podcastUrl: "", probeAnswer: .wantsLogin,
            assetUrl: feedHostAudio, assetHasLogin: true, probeCalls: 1, resolverGetsLogin: true),
        // A restored item: the login is read at play time, then routed exactly as an enqueue-time one.
        Row(name: "12 feed host, login from the Keychain", audioUrl: feedHostAudio, loginFromKeychain: true,
            assetUrl: feedHostAudio, assetHasLogin: true, probeCalls: 0, resolverGetsLogin: true),
        Row(name: "13 other host, open, login from the Keychain", audioUrl: otherHostAudio, loginFromKeychain: true,
            probeAnswer: .open(openAudio),
            assetUrl: openAudio, assetHasLogin: false, probeCalls: 1, resolverGetsLogin: nil),
        // P3 on: the route and the probe see the stripped address, the one actually contacted.
        Row(name: "14 P3 strips a tracker to the feed host", audioUrl: trackedFeedHostAudio, privacyMode: true,
            contacted: feedHostAudio,
            assetUrl: feedHostAudio, assetHasLogin: true, probeCalls: 0, resolverGetsLogin: true),
        Row(name: "15 P3 strips a tracker to another host that asks", audioUrl: trackedOtherHostAudio,
            privacyMode: true, contacted: otherHostAudio, probeAnswer: .wantsLogin,
            assetUrl: otherHostAudio, assetHasLogin: true, probeCalls: 1, resolverGetsLogin: true),
    ]

    // MARK: - Where the login goes

    @MainActor
    func test_playEpisode_sendsTheFeedLogin_onlyToItsOwnHostOrAnAudioHostThatAsks_table() async {
        for row in Self.rows {
            let contacted = row.contacted ?? row.audioUrl
            let resolver = RecordingResolver(stubbed: row.resolvesTo.map { [contacted: $0] } ?? [:])
            let probe = ProbeStub(answer: row.probeAnswer)
            let keychainLogin = row.hasLogin && row.loginFromKeychain ? Self.login["Authorization"] : nil
            let (manager, assets) = makeManager(resolver: resolver, probe: probe, online: row.online,
                                                keychainLogin: keychainLogin.map { (row.podcastUrl, $0) })
            let item = protectedItem(id: "row-\(row.name)", audioUrl: row.audioUrl, podcastUrl: row.podcastUrl,
                                     hasLogin: row.hasLogin && !row.loginFromKeychain, privacyMode: row.privacyMode)
            if row.privacyMode {
                XCTAssertEqual(TrackingURLStripper.strip(row.audioUrl).url, contacted,
                               "Precondition, row \(row.name): P3 strips the tracker, and contacts this address")
                XCTAssertNotEqual(contacted, row.audioUrl, "Precondition, row \(row.name): P3 changes the address")
            }

            await manager.playEpisode(item)

            let built = assets()
            let probed = await probe.calls
            let resolved = await resolver.calls
            XCTAssertEqual(built.map { $0.url }, [row.assetUrl],
                           "Row \(row.name): the player asset must be built once, for this URL")
            XCTAssertEqual(built.first?.headers, row.assetHasLogin ? Self.login : nil,
                           "Row \(row.name): the login on the player asset")
            XCTAssertEqual(probed, Array(repeating: contacted, count: row.probeCalls),
                           "Row \(row.name): the unauthenticated probe")
            if let getsLogin = row.resolverGetsLogin {
                XCTAssertEqual(resolved.map { $0.url }, [contacted], "Row \(row.name): the resolver must run once")
                XCTAssertEqual(resolved.first?.headers, getsLogin ? Self.login : nil,
                               "Row \(row.name): the login on the resolver's request")
            } else {
                XCTAssertEqual(resolved.map { $0.url }, [], "Row \(row.name): the resolver must not run")
            }
            XCTAssertEqual(manager.currentItem?.authHeaders, row.hasLogin ? Self.login : nil,
                           "Row \(row.name): currentItem keeps the feed's login, which says the feed has one")

            manager.stop()
        }
    }

    // MARK: - A replaced load

    /// The probe is a new suspension point in `playEpisode`. A load the listener replaced while it waited must stop
    /// there: it must not go on to resolve its address with the login, and must never build a player asset.
    @MainActor
    func test_aLoadReplacedDuringItsLoginProbe_neitherResolvesNorBuildsAnAsset() async {
        let reached = expectation(description: "the first load reached its login probe")
        let probe = ProbeStub(answer: .wantsLogin, holdingAndSignalling: reached)
        let resolver = RecordingResolver()
        let (manager, assets) = makeManager(resolver: resolver, probe: probe, online: true)

        let first = protectedItem(id: "first", audioUrl: Self.otherHostAudio)
        let firstLoad = Task { await manager.playEpisode(first) }
        await fulfillment(of: [reached], timeout: 3)

        // On the feed's own host, so it never enters the held probe.
        let second = protectedItem(id: "second", audioUrl: "https://pod.example.com/b.mp3")
        await manager.playEpisode(second)
        await probe.release()
        await firstLoad.value

        let resolved = await resolver.calls
        XCTAssertEqual(manager.currentItem?.id, second.id, "Precondition: the second load replaced the first")
        XCTAssertEqual(assets().map { $0.url }, [second.audioUrl],
                       "The replaced load built a player asset after its probe returned")
        XCTAssertEqual(resolved.map { $0.url }, [second.audioUrl],
                       "The replaced load went on to resolve its address, with the login, after its probe returned")

        manager.stop()
    }

    // MARK: - Helpers

    /// An engine whose only ways out are the stubs: no Keychain, no audio session, no probe or resolver traffic, and
    /// a player asset that cannot reach the network. Returns a reader for every asset it built, with its headers.
    /// - Parameter keychainLogin: the feed URL the live login lookup knows, and the `Authorization` value it returns
    ///   for it; nil: it finds no login for any feed.
    @MainActor
    private func makeManager(resolver: RecordingResolver, probe: ProbeStub, online: Bool,
                             keychainLogin: (feed: String, header: String)? = nil)
        -> (AudioManager, () -> [(url: String, headers: [String: String]?)]) {
        let manager = AudioManager(urlResolver: resolver, sessionActivator: TranscriptNoopSession())
        manager.networkMonitor = MockNetworkMonitor(isConnected: online)
        manager.authHeaderResolver = { feed in feed == keychainLogin?.feed ? keychainLogin?.header : nil }
        manager.loginProbe = { await probe.probe($0) }
        final class Built { var assets: [(url: String, headers: [String: String]?)] = [] }
        let built = Built()
        manager.assetFactory = { url, headers in
            built.assets.append((url.absoluteString, headers))
            return AVURLAsset(url: Self.inertAsset)
        }
        return (manager, { built.assets })
    }

    private func protectedItem(id: String, audioUrl: String,
                               podcastUrl: String = StreamLoginHostScopeTests.feed,
                               hasLogin: Bool = true, privacyMode: Bool = false) -> QueueItem {
        var item = QueueItem(
            id: id, title: "Episode \(id)", podcastTitle: "Protected Pod",
            audioUrl: audioUrl, artworkUrl: nil,
            durationSeconds: 3600, positionSeconds: 0,
            podcastUrl: podcastUrl, pubDate: nil
        )
        if hasLogin { item.authHeaders = Self.login }
        item.privacyMode = privacyMode
        return item
    }
}

/// Records every resolve with the headers it was given, and answers a stubbed URL or echoes the input.
private actor RecordingResolver: EpisodeURLResolving {
    private let stubbed: [String: String]
    private(set) var calls: [(url: String, headers: [String: String]?)] = []

    init(stubbed: [String: String] = [:]) { self.stubbed = stubbed }

    func resolveUrl(_ originalUrl: String, headers: [String: String]?) async -> String {
        calls.append((originalUrl, headers))
        return stubbed[originalUrl] ?? originalUrl
    }

    func invalidate(_ url: String) {}
}

/// Stands in for `EnclosureLoginProbe`: records each URL it is asked about and answers `answer`. Given `reached`, it
/// parks every call until `release()` and fulfils `reached` on the first.
private actor ProbeStub {
    private let answer: StreamLoginPolicy.ProbeResult
    private let reached: XCTestExpectation?
    private var released: Bool
    private var parked: [CheckedContinuation<Void, Never>] = []
    private(set) var calls: [String] = []

    init(answer: StreamLoginPolicy.ProbeResult, holdingAndSignalling reached: XCTestExpectation? = nil) {
        self.answer = answer
        self.reached = reached
        self.released = reached == nil
    }

    func probe(_ audioURL: String) async -> StreamLoginPolicy.ProbeResult {
        calls.append(audioURL)
        if calls.count == 1 { reached?.fulfill() }
        if !released { await withCheckedContinuation { parked.append($0) } }
        return answer
    }

    func release() {
        released = true
        for continuation in parked { continuation.resume() }
        parked.removeAll()
    }
}
