// YourPodsTests/FeedAddressTests.swift
import XCTest
@testable import YourPods

/// The address rules: trim, map the `feed:` family to https, move `user:pass@` into credentials, nothing else.
final class FeedAddressTests: XCTestCase {

    func test_normalize_mapsSchemes_trims_andSplitsCredentials() {
        let cases: [(input: String, address: String?, user: String?, password: String?)] = [
            ("  https://example.com/feed.xml \n", "https://example.com/feed.xml", nil, nil),
            ("http://example.com/feed", "http://example.com/feed", nil, nil),
            ("feed://example.com/rss", "https://example.com/rss", nil, nil),
            ("FEED://example.com/rss", "https://example.com/rss", nil, nil),
            ("feed:https://example.com/rss", "https://example.com/rss", nil, nil),
            ("feed:http://example.com/rss", "http://example.com/rss", nil, nil),
            ("pcast://example.com/rss", "https://example.com/rss", nil, nil),
            ("itpc://example.com/rss", "https://example.com/rss", nil, nil),
            ("podcast://example.com/rss", "https://example.com/rss", nil, nil),
            ("https://alice:s%40cret@private.example.com/feed?token=1",
             "https://private.example.com/feed?token=1", "alice", "s@cret"),
            ("https://bob@private.example.com/feed", "https://private.example.com/feed", "bob", ""),
            // An @ in the path is not a credential.
            ("https://example.com/a@b", "https://example.com/a@b", nil, nil),
            // Case and query are kept as written: no other rewriting.
            ("https://Example.com/Feed?A=1&b=2", "https://Example.com/Feed?A=1&b=2", nil, nil),
            ("   ", nil, nil, nil),
        ]
        for c in cases {
            let normalized = FeedAddress.normalize(c.input)
            XCTAssertEqual(normalized?.address, c.address, c.input)
            XCTAssertEqual(normalized?.credentials?.username, c.user, c.input)
            XCTAssertEqual(normalized?.credentials?.password, c.password, c.input)
        }
    }

    func test_isAddable_needsHTTPAHostAndTheLengthLimit() {
        let prefix = "https://e.com/"                      // 14 bytes
        let atLimit = prefix + String(repeating: "a", count: FeedURLLimit.maxBytes - prefix.utf8.count)
        let cases: [(String, Bool)] = [
            ("https://example.com/feed", true),
            ("http://example.com/feed", true),
            (atLimit, true),
            (atLimit + "a", false),
            ("ftp://example.com/feed", false),
            ("javascript:alert(1)", false),
            ("https://", false),
            ("example.com/feed", false),
        ]
        for (address, expected) in cases {
            XCTAssertEqual(FeedAddress.isAddable(address), expected, "\(address.prefix(40))… (\(address.utf8.count) bytes)")
        }
    }

    func test_feedURLLimit_countsUTF8Bytes_notCharacters() {
        let prefix = "https://e.com/"                      // 14 bytes; "é" is 2 bytes
        let at = prefix + String(repeating: "é", count: (FeedURLLimit.maxBytes - 14) / 2)   // 2,048 bytes
        XCTAssertEqual(at.utf8.count, 2_048)
        XCTAssertTrue(FeedURLLimit.isAcceptable(at))
        XCTAssertFalse(FeedURLLimit.isAcceptable(at + "é"))
    }

    func test_basicAuthHeader_isTheBasicForm() {
        XCTAssertEqual(FeedCredentials(username: "alice", password: "pw").basicAuthHeader, "Basic YWxpY2U6cHc=")
    }
}
