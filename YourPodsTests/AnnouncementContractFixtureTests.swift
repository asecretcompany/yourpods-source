import CryptoKit
import XCTest
@testable import YourPods

/// Pins the four vendored What's New and News contract fixtures to the bytes the site published.
///
/// Source: yourpods-site `contract/fixtures/` on origin/main at commit 97651ddac8c4939df570a77a6578c4515610122c, read with
/// `git show`: `whats-new.json` vendored here as `whats-new-contract.json`, `news.json` as `news-contract.json`, and the hostile
/// files the site must never publish, `hostile/whats-new.json` as `whats-new-hostile-contract.json` and `hostile/news.json` as
/// `news-hostile-contract.json`. The site owns these files: never edit them here. When the site changes a fixture, vendor the new
/// bytes and change the hash below in the same commit, citing the new site commit in this comment and in the `.provenance.json`
/// beside the file.
final class AnnouncementContractFixtureTests: XCTestCase {

    func test_vendoredContractFixtures_matchTheSitesBytes() {
        let pins: [(name: String, sha256: String)] = [
            ("whats-new-contract", "dc10d1e89273b5cddd24d84e0ec06957bd463163917a7cfd7e9d701f6ee70848"),
            ("news-contract", "27fc1335ca4f611b7cc623dd20455fe88d0f82857a2d53e22f235963d7b8a6c6"),
            ("whats-new-hostile-contract", "1161f13dccbbde818c4f603ddac157224553d56f94c14306da4f07e18110627c"),
            ("news-hostile-contract", "df34e48142026001e0866b058156d571dff14b2373a118f015f2823acfd1c059"),
        ]
        for pin in pins {
            let hash = (try? ServerFixtures.data(pin.name)).map { data in
                SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            }
            XCTAssertEqual(hash, pin.sha256, "\(pin.name).json is not the site's fixture byte for byte (nil: not vendored)")
        }
    }

    /// The bundle carries all four, not only the source tree (`ServerFixtures.data` falls back to it), so a fixture vendored without
    /// `xcodegen generate` and a committed project fails here.
    func test_vendoredContractFixtures_areInTheTestBundle() {
        for name in ["whats-new-contract", "news-contract", "whats-new-hostile-contract", "news-hostile-contract"] {
            XCTAssertNotNil(Bundle(for: AnnouncementContractFixtureTests.self).url(forResource: name, withExtension: "json"),
                            "\(name).json is not a test bundle resource: run `xcodegen generate` and commit YourPods.xcodeproj")
        }
    }
}
