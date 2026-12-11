import XCTest
import AVFoundation
@testable import YourPods

/// `playEpisode` must not hand a protected feed's credentials to whatever host
/// the redirect chain happens to end at.
///
/// This is the third site of one bug. `URLResolver.RedirectTracker` strips the
/// `Authorization` header on a cross-host hop, and `RSSService.FeedAuthDelegate`
/// was fixed to do the same — but `playEpisode` then re-attached the very same
/// header to the *resolved* URL, which is by definition the far end of that
/// chain. The strip was undone one line later.
///
/// It is the worst of the three because crossing hosts is the normal case here,
/// not an attack: `URLResolver`'s own documentation describes the expected shape
/// as `pscrb.fm → mgln.ai → swap.fm → art19 → CDN`. Every one of those tracking
/// hops was being offered the user's feed password.
@MainActor
final class PlaybackAuthRedirectTests: XCTestCase {

    private static let credential = "Basic dXNlcjpwYXNzd29yZA=="

    // MARK: - Harness

    /// Records what `playEpisode` attaches, without touching the network.
    ///
    /// `positionSeconds` stays 0 in every fixture: an awaited seek against an
    /// unreachable asset never completes under the simulator and hangs the run
    /// with no output.
    private func run(
        audioUrl: String,
        resolvesTo: String,
        feedUrl: String = "https://private.example.com/feed.xml"
    ) async -> (url: URL?, headers: [String: String]?) {
        let resolver = GatedURLResolver()
        await resolver.stub(audioUrl, resolvesTo: resolvesTo)

        let manager = AudioManager(urlResolver: resolver)
        // Never consult the real Keychain.
        manager.authHeaderResolver = { _ in nil }
        // Every fixture's audio is on its feed's host, so the other-host probe never runs. If a fixture change made
        // it run, this fails the test instead of sending a real request.
        manager.loginProbe = { _ in
            XCTFail("Every fixture's audio is on its feed's host: the unauthenticated login probe must not run")
            return .unknown
        }

        var captured: (url: URL?, headers: [String: String]?) = (nil, nil)
        manager.assetFactory = { url, headers in
            captured = (url, headers)
            return AVURLAsset(url: url)
        }

        var item = QueueItem(
            id: "ep-1",
            title: "Episode",
            podcastTitle: "Protected Podcast",
            audioUrl: audioUrl,
            artworkUrl: nil,
            durationSeconds: 3600,
            positionSeconds: 0,
            podcastUrl: feedUrl,
            pubDate: nil
        )
        item.authHeaders = ["Authorization": Self.credential]

        await manager.playEpisode(item, autoPlay: false)
        return captured
    }

    // MARK: - The leak

    func test_playEpisode_doesNotSendFeedCredentials_toACrossHostRedirectTarget() async {
        let captured = await run(
            audioUrl: "https://private.example.com/ep1.mp3",
            resolvesTo: "https://cdn.tracking-network.net/audio/ep1.mp3"
        )

        XCTAssertEqual(captured.url?.host, "cdn.tracking-network.net",
                       "Precondition: the resolved URL must be the cross-host one, or this proves nothing")
        XCTAssertNil(captured.headers,
                     "The feed password must not follow the chain to a host the user never authenticated to")
    }

    func test_playEpisode_doesNotSendFeedCredentials_acrossAnHTTPSToHTTPDowngrade() async {
        let captured = await run(
            audioUrl: "https://private.example.com/ep1.mp3",
            resolvesTo: "http://private.example.com/ep1.mp3"
        )

        XCTAssertNil(captured.headers,
                     "Same host is not enough — ATS is disabled app-wide, so the downgrade really does put the credential on the wire in cleartext")
    }

    /// EDGE: a subdomain is a different host and must not inherit the credential.
    func test_playEpisode_doesNotSendFeedCredentials_toASubdomainOfTheOriginalHost() async {
        let captured = await run(
            audioUrl: "https://private.example.com/ep1.mp3",
            resolvesTo: "https://evil.private.example.com/ep1.mp3"
        )

        XCTAssertNil(captured.headers)
    }

    // MARK: - Protected feeds must keep working

    /// The half that stops this fix from being a playback regression: a private
    /// feed whose audio stays on its own host still gets authenticated.
    func test_playEpisode_stillSendsFeedCredentials_whenTheChainStaysOnTheSameHost() async {
        let captured = await run(
            audioUrl: "https://private.example.com/ep1.mp3",
            resolvesTo: "https://private.example.com/cdn/ep1.mp3"
        )

        XCTAssertEqual(captured.headers?["Authorization"], Self.credential,
                       "A same-host redirect is the ordinary shape of a private feed — stripping here would break paid subscriptions")
    }

    /// No redirect at all is the most common case of all.
    func test_playEpisode_stillSendsFeedCredentials_whenThereIsNoRedirect() async {
        let captured = await run(
            audioUrl: "https://private.example.com/ep1.mp3",
            resolvesTo: "https://private.example.com/ep1.mp3"
        )

        XCTAssertEqual(captured.headers?["Authorization"], Self.credential)
    }

    /// An http feed redirecting within its own host keeps working: it was
    /// already cleartext by the user's own choice of feed URL, so refusing here
    /// would break self-hosted servers to protect nothing.
    func test_playEpisode_stillSendsFeedCredentials_forAnHTTPFeedRedirectingWithinItsHost() async {
        let captured = await run(
            audioUrl: "http://nas.local/ep1.mp3",
            resolvesTo: "http://nas.local/media/ep1.mp3",
            feedUrl: "http://nas.local/feed.xml"
        )

        XCTAssertEqual(captured.headers?["Authorization"], Self.credential)
    }
}
