import XCTest
import AVFoundation
@testable import YourPods

/// The streaming path is the surface where a host currently cannot tell it is
/// us at all: `AVURLAsset` does not pick up CFNetwork's default User-Agent the
/// way `URLSession` does, so these requests go out as `AppleCoreMedia/…`,
/// attributed to nobody.
///
/// `AVURLAsset` exposes no getter for the options it was constructed with, so
/// coverage has to run against the pure function that builds the dictionary —
/// the same idiom `EmbeddedChapterExtractor.assetOptions` already uses.
final class StreamingUserAgentTests: XCTestCase {

    private let episodeURL = URL(string: "https://traffic.megaphone.fm/ABCD1234.mp3")!

    func test_assetOptions_carryTheFrozenUserAgent_forAPodcastHost() {
        let options = AudioManager.assetOptions(url: episodeURL, headers: nil)

        XCTAssertEqual(options[AVURLAssetHTTPUserAgentKey] as? String, HTTPUserAgent.thirdParty)
    }

    /// The unauthenticated stream is the common case, and the one that used to
    /// pass `nil` options entirely.
    func test_assetOptions_carryTheUserAgent_evenWithNoAuthHeaders() {
        for headers in [nil, [:]] as [[String: String]?] {
            let options = AudioManager.assetOptions(url: episodeURL, headers: headers)
            XCTAssertNotNil(options[AVURLAssetHTTPUserAgentKey], "UA dropped when headers were \(String(describing: headers))")
        }
    }

    /// Adding the UA must not cost the protected-feed credentials.
    func test_assetOptions_keepAuthHeaders_alongsideTheUserAgent() {
        let options = AudioManager.assetOptions(url: episodeURL, headers: ["Authorization": "Bearer tok"])

        XCTAssertEqual(options["AVURLAssetHTTPHeaderFieldsKey"] as? [String: String],
                       ["Authorization": "Bearer tok"])
        XCTAssertEqual(options[AVURLAssetHTTPUserAgentKey] as? String, HTTPUserAgent.thirdParty)
    }

    /// The version must not ride along to a podcast host on the streaming path
    /// any more than on the download path.
    func test_assetOptions_neverLeakTheBuild_toAPodcastHost() {
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        XCTAssertFalse(build.isEmpty)

        let ua = AudioManager.assetOptions(url: episodeURL, headers: nil)[AVURLAssetHTTPUserAgentKey] as? String

        XCTAssertNotNil(ua)
        XCTAssertFalse(ua!.contains("(\(build))"), "streaming UA leaked the build: \(ua!)")
    }

    /// Routing goes through `forURL`, so a self-hosted episode on our own
    /// domain is first-party here too — same rule as every other call site.
    func test_assetOptions_useTheFirstPartyString_forYourPodsApp() {
        let options = AudioManager.assetOptions(url: URL(string: "https://cdn.yourpods.app/ep.mp3")!, headers: nil)

        XCTAssertEqual(options[AVURLAssetHTTPUserAgentKey] as? String, HTTPUserAgent.firstParty)
    }
}
