import XCTest
@testable import YourPods

/// Guards the privacy decision behind the User-Agent split.
///
/// Podcast hosts — and every other third party — see a string frozen at `1.0`
/// forever, because a UA that moves with each build is a fingerprinting
/// surface. Only `yourpods.app` ever sees the build that produced the request.
///
/// These tests go through `forURL` rather than reading `thirdParty` and
/// `firstParty` in isolation: asserting the two constants separately cannot
/// tell a working router from one that hands the versioned string to everyone.
final class HTTPUserAgentTests: XCTestCase {

    // Read from the bundle, not from literals. The release procedure bumps
    // CURRENT_PROJECT_VERSION on every run, so a hardcoded build number would
    // stop guarding anything the moment it rotted.
    private var marketingVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    }
    private var buildNumber: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
    }

    /// Real podcast hosts, plus lookalikes that a naive
    /// `contains("yourpods.app")` would wrongly treat as ours.
    private static let thirdPartyURLs = [
        "https://traffic.megaphone.fm/ABCD1234567890.mp3",
        "https://dts.podtrac.com/redirect.mp3/example.com/episode.mp3",
        "https://chrt.fm/track/ABC123/example.com/episode.mp3",
        "https://anchor.fm/s/1a2b3c/podcast/play/99/episode.mp3",
        "https://pdst.fm/e/example.com/episode.mp3",
        "https://cdn.simplecast.com/audio/abc/episode.mp3",
        // Lookalikes — each one leaks the build number under a substring match.
        "https://yourpods.app.evil.com/episode.mp3",
        "https://notyourpods.app/episode.mp3",
        "https://evil-yourpods.app.example.com/episode.mp3",
        "https://yourpods.app.co/episode.mp3",
        "https://myyourpods.app/episode.mp3",
    ]

    // MARK: - The guard

    func test_forURL_neverLeaksVersionOrBuild_toThirdPartyHosts() {
        XCTAssertFalse(marketingVersion.isEmpty, "Bundle has no CFBundleShortVersionString — the guard below would be vacuous")
        XCTAssertFalse(buildNumber.isEmpty, "Bundle has no CFBundleVersion — the guard below would be vacuous")

        for urlString in Self.thirdPartyURLs {
            let url = URL(string: urlString)!
            let ua = HTTPUserAgent.forURL(url)

            XCTAssertFalse(
                ua.contains(marketingVersion),
                "\(url.host!) was sent MARKETING_VERSION (\(marketingVersion)) in: \(ua)"
            )
            XCTAssertFalse(
                ua.contains("(\(buildNumber))"),
                "\(url.host!) was sent CURRENT_PROJECT_VERSION (\(buildNumber)) in: \(ua)"
            )
            XCTAssertEqual(ua, HTTPUserAgent.thirdParty, "\(url.host!) did not get the frozen string")
        }
    }

    func test_forURL_carriesVersionAndBuild_forYourPodsApp() {
        let url = URL(string: "https://yourpods.app/api/v1/sync")!
        let ua = HTTPUserAgent.forURL(url)

        XCTAssertTrue(ua.contains(marketingVersion), "First-party UA lost MARKETING_VERSION: \(ua)")
        XCTAssertTrue(ua.contains("(\(buildNumber))"), "First-party UA lost CURRENT_PROJECT_VERSION: \(ua)")
        XCTAssertEqual(ua, HTTPUserAgent.firstParty)
    }

    func test_forURL_treatsSubdomainsOfYourPodsApp_asFirstParty() {
        // `sync.yourpods.app` is the real one: ShareClient posts there. Under a
        // bare `host == "yourpods.app"` check it would silently fall back to the
        // frozen string and we would simply never get the build attribution the
        // versioned path exists for — a no-op with nothing failing.
        for urlString in ["https://sync.yourpods.app/api/yourpods/share/create",
                          "https://api.yourpods.app/v1/me",
                          "https://share.yourpods.app/x/abc",
                          "https://YourPods.App/api/v1/sync"] {
            let ua = HTTPUserAgent.forURL(URL(string: urlString)!)
            XCTAssertEqual(ua, HTTPUserAgent.firstParty, "\(urlString) should be first-party")
        }
    }

    /// An unknown destination is a third-party destination.
    func test_forURL_fallsBackToTheFrozenString_forNilURLAndHostlessURL() {
        XCTAssertEqual(HTTPUserAgent.forURL(nil), HTTPUserAgent.thirdParty)
        XCTAssertEqual(HTTPUserAgent.forURL(URL(string: "file:///var/tmp/episode.mp3")), HTTPUserAgent.thirdParty)
    }

    // MARK: - Shape of the two strings

    /// The `1.0` is permanent and deliberate. If this fails because someone
    /// wired the third-party string to MARKETING_VERSION, that is the bug.
    func test_thirdParty_isFrozenAtOnePointZero() {
        XCTAssertEqual(
            HTTPUserAgent.thirdParty,
            "YourPods/1.0 (+https://yourpods.app/; \(HTTPUserAgent.platformDescriptor))"
        )
        XCTAssertTrue(HTTPUserAgent.thirdParty.hasPrefix("YourPods/1.0 "))
    }

    func test_firstParty_carriesVersionAndBuildInSpecFormat() {
        XCTAssertEqual(
            HTTPUserAgent.firstParty,
            "YourPods/\(marketingVersion) (\(buildNumber)) (+https://yourpods.app/; \(HTTPUserAgent.platformDescriptor))"
        )
    }

    /// The aliasing failure this suite exists to catch: if the two strings are
    /// equal, every routing assertion above passes while proving nothing.
    func test_theTwoStringsAreActuallyDifferent() {
        XCTAssertNotEqual(HTTPUserAgent.thirdParty, HTTPUserAgent.firstParty)
    }

    func test_platformDescriptor_isOneOfTheThreeSupportedValues() {
        XCTAssertTrue(
            ["iOS podcast app", "macOS podcast app", "Apple Watch podcast app"]
                .contains(HTTPUserAgent.platformDescriptor),
            "Unexpected platform descriptor: \(HTTPUserAgent.platformDescriptor)"
        )
    }

    /// iPad folds into iOS — the test bundle runs on iOS, so this pins the
    /// descriptor the phone and the iPad both send.
    func test_platformDescriptor_isIOS_whenRunningOnIOS() {
        XCTAssertEqual(HTTPUserAgent.platformDescriptor, "iOS podcast app")
    }

    // MARK: - The URLRequest seam

    func test_applyYourPodsUserAgent_setsTheHeaderForTheRequestsOwnURL() {
        var thirdPartyRequest = URLRequest(url: URL(string: "https://traffic.megaphone.fm/x.mp3")!)
        thirdPartyRequest.applyYourPodsUserAgent()
        XCTAssertEqual(thirdPartyRequest.value(forHTTPHeaderField: "User-Agent"), HTTPUserAgent.thirdParty)

        var firstPartyRequest = URLRequest(url: URL(string: "https://yourpods.app/api/v1/sync")!)
        firstPartyRequest.applyYourPodsUserAgent()
        XCTAssertEqual(firstPartyRequest.value(forHTTPHeaderField: "User-Agent"), HTTPUserAgent.firstParty)
    }
}
